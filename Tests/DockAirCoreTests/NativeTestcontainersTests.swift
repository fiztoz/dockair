import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_TESTCONTAINERS"] == "1"))
func nativeTestcontainersNode() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    let example = root + "/examples/testcontainers"
    guard FileManager.default.fileExists(atPath: example + "/node_modules/testcontainers/package.json") else {
        throw invalid("install the pinned test client first: npm ci --prefix examples/testcontainers --ignore-scripts")
    }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("TESTCONTAINERS_") && $0.key != "DEBUG"
    }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["TESTCONTAINERS_HOST_OVERRIDE"] = "127.0.0.1"
    environment["TESTCONTAINERS_RYUK_DISABLED"] = "true"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    @Sendable func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
    }
    do {
        let result = try await ProcessRunner(binary: try executablePath("node"), environment: environment).run(
            [example + "/verify.mjs", String(try availablePort()), "dockair-testcontainers-" + newID().prefix(10)],
            timeout: .seconds(180))
        #expect(result.code == 0, "\(String(decoding: result.stdout + result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("testcontainers-native-ok"))
        let remaining = store.snapshot().containers.count
        #expect(remaining == 0, "Testcontainers did not remove its workloads")
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}
