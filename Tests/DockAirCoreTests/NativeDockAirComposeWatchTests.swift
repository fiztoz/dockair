import Foundation
import Testing

@testable import DockAirCore

private let nativeWatchEnabled =
    ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
    && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_ENGINE_WATCH"] == "1"

@Test(.enabled(if: nativeWatchEnabled))
func nativeDockAirWatchSync() async throws {
    try await runNativeDockAirWatch(rebuild: false)
}

@Test(.enabled(if: nativeWatchEnabled && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILD"] == "1"))
func nativeDockAirWatchRebuild() async throws {
    try await runNativeDockAirWatch(rebuild: true)
}

private func runNativeDockAirWatch(rebuild: Bool) async throws {
    let runtime = try await NativeRuntime()
    _ = try await runtime.image("python:3.12-alpine")
    let baseline = try await capturePhase2Profile(runtime)
    if rebuild {
        try #require(
            ["running", "stopped"].contains(baseline.containers["buildkit"] ?? ""), "Configure the Apple builder first")
    }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let directory = try temporaryDirectory()
    let checkout = URL(fileURLWithPath: directory + "/checkout")
    try FileManager.default.copyItem(
        at: root.appendingPathComponent(rebuild ? "examples/compose-build" : "examples/compose-watch"), to: checkout)
    let project = "dockairwatch-" + String(newID().prefix(12))
    let image = try runtime.normalizeImageReference(project + "-web:latest")
    try #require(!baseline.images.contains { $0.hasPrefix(image + "|") })
    try Data(project.utf8).write(to: URL(fileURLWithPath: directory + "/watch-project"))
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    func restoreFixture() async throws {
        for record in store.snapshot().containers.values
        where record.config["Labels"]["com.dockair.compose.project"].string == project {
            let response = await gateway.handle(
                try Request(method: "DELETE", uri: "/containers/\(record.id)?force=true"))
            try #require(response.status == 204 || response.status == 404)
        }
        if rebuild {
            if try await runtime.images().contains(where: { $0["buildReference"].string == image }) {
                try await runtime.untagImage(image)
            }
            if baseline.containers["buildkit"] == "stopped",
                try await runtime.container("buildkit")["status"]["state"].string == "running"
            {
                try await runtime.stop("buildkit", seconds: 10, signal: nil)
            }
        }
    }
    do {
        var environment = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("COMPOSE_") && !$0.key.hasPrefix("BUILDX_")
                && !$0.key.hasPrefix("BUILDKIT_") && !$0.key.hasPrefix("DOCKAIR_")
        }
        environment["DOCKER_HOST"] = "unix://" + server.socket
        environment["DOCKER_CONFIG"] = directory + "/client"
        let plugins = directory + "/client/cli-plugins"
        try privateDirectory(plugins)
        for plugin in rebuild ? ["docker-compose", "docker-buildx"] : ["docker-compose"] {
            try FileManager.default.createSymbolicLink(
                atPath: plugins + "/" + plugin, withDestinationPath: try executablePath(plugin))
        }
        let verifier = ProcessRunner(binary: try executablePath("node"), environment: environment)
        let binary =
            ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"]
            ?? root.appendingPathComponent("bin/dockair").path
        let result = try await verifier.run(
            [
                root.appendingPathComponent("examples/compose-watch/verify-dockair.mjs").path,
                rebuild ? "rebuild" : "sync", directory, project, binary,
            ], timeout: .seconds(360))
        print(String(decoding: result.stdout, as: UTF8.self))
        try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        try #require(store.snapshot().containers.isEmpty && store.snapshot().networks.isEmpty)
        try await restoreFixture()
        try #require(try await capturePhase2Profile(runtime) == baseline, "retained fixture \(directory)")
    } catch {
        do { try await restoreFixture() } catch { Issue.record("Watch fixture cleanup failed: \(error)") }
        await server.stop()
        if try await capturePhase2Profile(runtime) == baseline {
            try FileManager.default.removeItem(atPath: directory)
        } else {
            Issue.record("Native inventory changed; retained fixture \(directory)")
        }
        throw error
    }
    await server.stop()
    try FileManager.default.removeItem(atPath: directory)
    print(
        "Watch restored \(baseline.containers.count) containers, \(baseline.networks.count) networks, \(baseline.volumes.count) volumes and \(baseline.images.count) image references."
    )
}
