import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_MIGRATION"] == "1"))
func nativeDockAirComposeMigrationLifecycle() async throws {
    let runtime = try await NativeRuntime()
    _ = try await runtime.image("python:3.12-alpine")
    let baseline = try await capturePhase2Profile(runtime)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let directory = try temporaryDirectory()
    let checkout = URL(fileURLWithPath: directory + "/checkout")
    try FileManager.default.copyItem(at: root.appendingPathComponent("examples/compose-migration"), to: checkout)
    let schema = checkout.appendingPathComponent("migrations/001.sql")
    let original = try String(contentsOf: schema, encoding: .utf8)
    try Data("SELECT body FROM deliberately_missing_table;\n".utf8).write(to: schema)
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let socket = directory + "/docker.sock"
    let server = try await GatewayServer.start(gateway: gateway, socket: socket)
    let project = "dockair-migrate-" + newID().prefix(10)
    let args = [
        "compose", "--socket", socket, "-p", String(project), "-f",
        checkout.appendingPathComponent("compose.yaml").path,
    ]
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    var environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("COMPOSE_") && !$0.key.hasPrefix("DOCKAIR_")
    }
    environment["DOCKER_CONFIG"] = directory + "/client"
    environment["DOCKER_HOST"] = "unix://" + socket
    let dockair = ProcessRunner(binary: binary, environment: environment)
    func inspect(_ service: String) async throws -> JSON? {
        let value = await gateway.handle(try Request(method: "GET", uri: "/containers/\(project)-\(service)-1/json"))
        if value.status == 404 { return nil }
        try #require(value.status == 200)
        return try JSON.decode(value.body)
    }
    do {
        let plugins = directory + "/client/cli-plugins"
        try privateDirectory(plugins)
        try FileManager.default.createSymbolicLink(
            atPath: plugins + "/docker-compose", withDestinationPath: try executablePath("docker-compose"))
        let fail = try await dockair.run(args + ["up", "-d"], timeout: .seconds(90))
        let diagnostic = String(decoding: fail.stderr, as: UTF8.self)
        try #require(fail.code != 0 && diagnostic.contains("migrate") && diagnostic.contains("code 1"), "\(diagnostic)")
        let failed = try #require(try await inspect("migrate"))
        try #require(failed["State"]["Status"].string == "exited" && failed["State"]["ExitCode"].int == 1)
        if let app = try await inspect("app") {
            try #require(app["State"]["Status"].string == "created")
            try #require(app["State"]["StartedAt"].string == "0001-01-01T00:00:00Z")
        }
        print(
            "Cold up correctly refused the application after the migration exited 1: \(diagnostic.trimmingCharacters(in: .whitespacesAndNewlines))"
        )

        // Only the private test copy records invocations. Counting committed rows proves that
        // repeated up actually ran the job again even when inspect timestamps have low precision.
        let counted =
            original
            + "\nCREATE TABLE IF NOT EXISTS fixture_runs (run INTEGER PRIMARY KEY);\nINSERT INTO fixture_runs DEFAULT VALUES;\n"
        try Data(counted.utf8).write(to: schema, options: .atomic)
        _ = try await dockair.checked(args + ["up", "-d", "--wait"], timeout: .seconds(90))
        let app = try #require(try await inspect("app"))
        let migrate = try #require(try await inspect("migrate"))
        try #require(
            migrate["Id"] == failed["Id"] && migrate["State"]["Status"].string == "exited"
                && migrate["State"]["ExitCode"].int == 0)
        try #require(app["State"]["Health"]["Status"].string == "healthy")
        let binding = try #require(app["NetworkSettings"]["Ports"]["8080/tcp"].array.first)
        try #require(binding["HostIp"].string == "127.0.0.1")
        let page = "http://127.0.0.1:" + binding["HostPort"].string + "/"
        let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
        func verifyApp(runs: Int) async throws {
            let content = try await ProcessRunner(binary: "/usr/bin/curl").checked([
                "--noproxy", "*", "--fail", "--silent", "--show-error", "--max-time", "5", page,
            ])
            try #require(String(decoding: content, as: UTF8.self) == "migration-ready\n")
            let count = try await docker.checked([
                "exec", app["Id"].string, "python3", "-c",
                "import sqlite3; print(sqlite3.connect('file:/data/app.sqlite?mode=ro', uri=True).execute('SELECT count(*) FROM fixture_runs').fetchone()[0])",
            ])
            try #require(
                String(decoding: count, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == String(runs))
        }
        try await verifyApp(runs: 1)
        let before = store.snapshot()
        try #require(before.containers.count == 2 && before.networks.isEmpty && before.volumes.count == 1)
        _ = try await dockair.checked(args + ["up", "-d"], timeout: .seconds(90))
        let reused = try #require(try await inspect("app"))
        let reran = try #require(try await inspect("migrate"))
        try #require(reused["Id"] == app["Id"] && reused["State"]["StartedAt"] == app["State"]["StartedAt"])
        try #require(reused["NetworkSettings"]["Ports"] == app["NetworkSettings"]["Ports"])
        try #require(
            reran["Id"] == migrate["Id"] && reran["State"]["Status"].string == "exited"
                && reran["State"]["ExitCode"].int == 0)
        try await verifyApp(runs: 2)
        try #require(
            store.snapshot().volumes == before.volumes
                && Set(store.snapshot().containers.keys) == Set(before.containers.keys))
        print(
            "Two successful migration runs on \(reran["Id"].string); application \(app["Id"].string) served its committed row at \(page) on the same start and volume"
        )
        _ = try await dockair.checked(args + ["down", "--volumes"], timeout: .seconds(90))
        let final = store.snapshot()
        try #require(final.containers.isEmpty && final.networks.isEmpty && final.volumes.isEmpty)
    } catch {
        for record in store.snapshot().containers.values {
            _ = await gateway.handle(try Request(method: "DELETE", uri: "/containers/\(record.id)?force=true"))
        }
        for (name, volume) in store.snapshot().volumes
        where volume["Labels"]["com.dockair.compose.project"].string == project {
            let token = volume["Labels"][composeVolumeInstanceLabel].string
            _ = await gateway.handle(
                try Request(method: "DELETE", uri: "/volumes/\(name)?dockair-volume-instance=\(name):\(token)"))
        }
        await server.stop()
        if try await capturePhase2Profile(runtime) == baseline {
            try FileManager.default.removeItem(atPath: directory)
        } else {
            Issue.record("Native inventory changed; retained migration fixture at \(directory)")
        }
        throw error
    }
    await server.stop()
    try #require(try await capturePhase2Profile(runtime) == baseline, "retained fixture \(directory)")
    try FileManager.default.removeItem(atPath: directory)
    print(
        "Restored \(baseline.containers.count) containers, \(baseline.networks.count) networks, \(baseline.volumes.count) volumes and \(baseline.images.count) image references."
    )
}
