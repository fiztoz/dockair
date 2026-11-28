import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_OPOSSUM"] == "1"))
func nativeDockAirComposeOpossum() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let file = root.appendingPathComponent("examples/compose-opossum/docker-compose.yml")
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let directory = try temporaryDirectory()
    let project = "opossum-" + String(newID().prefix(12))
    let services = ["gateway", "api", "postgres", "cache"]
    let overlay = URL(fileURLWithPath: directory + "/private-compose.yaml")
    var isolation = "services:\n"
    for name in services {
        isolation += "  \(name):\n    container_name: \(project)-\(name)\n"
        if name == "gateway" { isolation += "    ports: !override [\"127.0.0.1::80\"]\n" }
    }
    try Data(isolation.utf8).write(to: overlay)
    let client = directory + "/client"
    try privateDirectory(client + "/cli-plugins")
    try FileManager.default.createSymbolicLink(
        atPath: client + "/cli-plugins/docker-compose", withDestinationPath: try executablePath("docker-compose"))
    let socket = directory + "/docker.sock"
    let state = directory + "/state"
    var environment = ProcessInfo.processInfo.environment.filter {
        !["DOCKER_", "DOCKAIR_", "COMPOSE_"].contains(where: $0.key.hasPrefix)
    }
    environment["DOCKER_CONFIG"] = client
    environment["DOCKER_HOST"] = "unix://" + socket
    environment["DOCKAIR_DEFAULT_NETWORK_ANCHOR"] = "0"
    let cli = ProcessRunner(binary: binary, environment: environment)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let options = ["-p", project, "-f", file.path, "-f", overlay.path]
    let compose = ["compose", "--socket", socket] + options
    let modelData = try await docker.checked(["compose"] + options + ["config", "--format", "json"])
    let model = try JSON.decode(modelData)
    let runtime = try await NativeRuntime()
    _ = try await runtime.image(serviceDNSImage)
    try #require(Set(model["services"].object.keys) == Set(services))
    for name in services {
        let service = model["services"][name]
        let ports = service["ports"].array
        if name == "gateway" {
            try #require(ports.count == 1 && ports[0]["host_ip"].string == "127.0.0.1" && ports[0]["target"].int == 80)
        } else {
            try #require(ports.isEmpty)
        }
        _ = try await runtime.image(service["image"].string)
    }
    let volumes = Set(model["volumes"].object.values.map { $0["name"].string })
    try #require(volumes == [project + "_postgres-data", project + "_redis-data"])
    let networks = Set(model["networks"].object.values.map { $0["name"].string })
    try #require(networks.count == 1 && networks.allSatisfy { $0.hasPrefix(project + "_") })
    let baseline = try await capturePhase2Profile(runtime)
    let endpoint = ["--socket", socket, "--data-dir", state]
    let expected: JSON = ["status": "ok", "platform": "Apple Container / MicroVM", "postgres": 1, "redis": "PONG"]
    func http(_ method: String, _ url: String) async throws -> JSON {
        let body = try await ProcessRunner(binary: "/usr/bin/curl").checked([
            "--noproxy", "*", "--fail", "--silent", "--show-error", "--max-time", "5", "--request", method, url,
        ])
        return try JSON.decode(body)
    }
    func startStack() async throws -> (url: String, ids: Set<String>) {
        _ = try await cli.checked(compose + ["up", "-d", "--wait"], timeout: .seconds(240))
        let inspected = try await docker.checked(["container", "inspect"] + services.map { project + "-" + $0 })
        let containers = try JSON.decode(inspected).array
        try #require(containers.count == services.count)
        var url = ""
        for (name, container) in zip(services, containers) {
            let labels = container["Config"]["Labels"]
            try #require(container["State"]["Running"].bool && labels["com.dockair.compose.service"].string == name)
            try #require(labels["com.dockair.compose.project"].string == project)
            let attachments = container["NetworkSettings"]["Networks"].object
            try #require(Set(attachments.keys) == networks)
            let bindings = container["NetworkSettings"]["Ports"].object.values.flatMap(\.array)
            if name == "gateway" {
                let binding = try #require(container["NetworkSettings"]["Ports"]["80/tcp"].array.first)
                let port = try #require(UInt16(binding["HostPort"].string))
                try #require(bindings.count == 1 && binding["HostIp"].string == "127.0.0.1" && port > 0)
                url = "http://127.0.0.1:\(port)"
            } else {
                try #require(bindings.isEmpty)
                try #require(attachments.values.first?["Aliases"].strings.contains(name) == true)
            }
        }
        let ids = Set(containers.map { $0["Id"].string })
        let listed = try await docker.checked(["ps", "-aq", "--no-trunc"])
        try #require(
            ids.count == 4
                && ids == Set(String(decoding: listed, as: UTF8.self).split(separator: "\n").map(String.init)))
        // Nginx can start accepting requests while its upstreams are still initializing on their first boot.
        let deadline = ContinuousClock.now + .seconds(60)
        while true {
            do {
                let response = try await http("GET", url + "/health")
                try #require(response == expected)
                break
            } catch let error as CommandError {
                guard ContinuousClock.now < deadline else { throw error }
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        return (url, ids)
    }
    func sql(_ statement: String, wrongPassword: Bool = false) async throws -> CommandResult {
        let script = """
            import json, sys
            from stackdb import connect_postgres, PostgresError
            try:
                with connect_postgres() as db:
                    print(json.dumps(db.script(sys.argv[1])))
            except PostgresError as error:
                sys.exit(error.sqlstate)
            """
        let credentials = wrongPassword ? ["-e", "PGPASSWORD=deliberately-wrong"] : []
        return try await cli.run(
            compose + ["exec", "-T", "-w", "/app"] + credentials + ["api", "python3", "-B", "-c", script, statement])
    }
    func cleanup() async throws {
        var teardownError: (any Error)?
        do { _ = try await cli.checked(compose + ["down", "--volumes"], timeout: .seconds(180)) } catch {
            teardownError = error
        }
        do { _ = try await cli.checked(["stop"] + endpoint) } catch { teardownError = error }
        try #require(try await capturePhase2Profile(runtime) == baseline, "Retained fixture \(directory)")
        if let teardownError { throw teardownError }
        let saved = try Store(directory: state).snapshot()
        try #require(saved.containers.isEmpty && saved.networks.isEmpty && saved.volumes.isEmpty)
        try FileManager.default.removeItem(atPath: directory)
    }
    _ = try await cli.checked(["start"] + endpoint)
    do {
        let first = try await startStack()
        try #require(try await http("GET", first.url + "/visits") == ["visits": 0])
        try #require(try await http("POST", first.url + "/visits") == ["visits": 1])
        let refused = try await sql("SELECT 1", wrongPassword: true)
        try #require(refused.code != 0 && String(decoding: refused.stderr, as: UTF8.self) == "28P01\n")
        let marker = newID()
        let seed = try await sql(
            "CREATE TABLE dockair_acceptance (marker text); INSERT INTO dockair_acceptance VALUES ('\(marker)')")
        try #require(seed.code == 0, "\(String(decoding: seed.stderr, as: UTF8.self))")

        _ = try await cli.checked(compose + ["down"], timeout: .seconds(180))
        let retained = try JSONDecoder().decode(
            Snapshot.self, from: Data(contentsOf: URL(fileURLWithPath: state + "/state.json")))
        try #require(retained.containers.isEmpty && retained.networks.isEmpty && Set(retained.volumes.keys) == volumes)
        let second = try await startStack()
        try #require(second.ids.isDisjoint(with: first.ids))
        try #require(try await http("GET", second.url + "/visits") == ["visits": 1])
        let recovered = try await sql("SELECT marker FROM dockair_acceptance")
        try #require(recovered.code == 0, "\(String(decoding: recovered.stderr, as: UTF8.self))")
        let expectedRow: JSON = [[.string(marker)]]
        try #require(try JSON.decode(recovered.stdout) == expectedRow)
        print(
            "Nginx served dependency health in both generations. Redis retained one visit and PostgreSQL retained the test row."
        )
    } catch {
        do { try await cleanup() } catch { Issue.record("Opossum fixture cleanup failed at \(directory): \(error)") }
        throw error
    }
    try await cleanup()
}
