import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_TESTCONTAINERS"] == "1"))
func nativeTestcontainersModules() async throws {
    try await nativeClientWorkflow(
        kind: "testcontainers", script: "verify-modules.mjs", marker: "testcontainers-modules-ok")
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DEVCONTAINERS"] == "1"))
func nativeDevContainersCLI() async throws {
    try await nativeClientWorkflow(kind: "devcontainers", script: "verify.mjs", marker: "devcontainers-native-ok")
}

private func nativeClientWorkflow(kind: String, script: String, marker: String) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    let example = root + "/examples/" + kind
    let dependency = kind == "devcontainers" ? "@devcontainers/cli" : "@testcontainers/postgresql"
    guard FileManager.default.fileExists(atPath: example + "/node_modules/" + dependency + "/package.json") else {
        throw invalid("install the pinned test clients first: npm ci --prefix examples/\(kind) --ignore-scripts")
    }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("TESTCONTAINERS_") && !$0.key.hasPrefix("RYUK_")
            && !$0.key.hasPrefix("BUILDX_") && $0.key != "DEBUG"
    }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["TESTCONTAINERS_HOST_OVERRIDE"] = "127.0.0.1"
    environment["TESTCONTAINERS_RYUK_RECONNECTION_TIMEOUT"] = "2s"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
        for network in store.snapshot().networks.values { try? await runtime.deleteNetwork(network["Name"].string) }
    }
    do {
        var argument = "dockair-modules-" + newID().prefix(10)
        if kind == "devcontainers" {
            argument = directory + "/dockair-workspace"
            try privateDirectory(argument)
            try FileManager.default.copyItem(atPath: example + "/.devcontainer", toPath: argument + "/.devcontainer")
        }
        let result = try await ProcessRunner(binary: try executablePath("node"), environment: environment).run(
            [example + "/" + script, String(argument)], timeout: .seconds(300))
        let output = String(decoding: result.stdout + result.stderr, as: UTF8.self)
        try #require(result.code == 0, "\(output)")
        try #require(output.contains(marker))
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while ContinuousClock.now < deadline && !store.snapshot().containers.isEmpty {
            try await Task.sleep(for: .milliseconds(100))
        }
        let snapshot = store.snapshot()
        #expect(snapshot.containers.isEmpty)
        #expect(snapshot.volumes.isEmpty)
        #expect(snapshot.networks.isEmpty)
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}
