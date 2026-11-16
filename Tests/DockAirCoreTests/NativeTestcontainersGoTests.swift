import Foundation
import Testing

@testable import DockAirCore

/// Runs examples/testcontainers-go (testcontainers-go 0.45) against a private gateway with
/// Ryuk enabled, then waits for Ryuk to remove everything the session created, itself included.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_TESTCONTAINERS"] == "1"))
func nativeTestcontainersGo() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    let example = root + "/examples/testcontainers-go"
    let go = try executablePath("go")
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("TESTCONTAINERS_")
    }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["GOFLAGS"] = "-mod=readonly"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    @Sendable func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
    }
    do {
        let result = try await ProcessRunner(binary: go, environment: environment).run(
            ["-C", example, "test", "-count=1", "-v", "./..."], timeout: .seconds(900))
        let output = String(decoding: result.stdout + result.stderr, as: UTF8.self)
        #expect(result.code == 0, "\(output)")
        #expect(!output.contains("--- FAIL") && output.contains("--- PASS: TestKafkaModule"), "\(output)")
        // Ryuk reaps after its 10-second reconnection timeout, then removes itself.
        let deadline = ContinuousClock.now + .seconds(60)
        while !store.snapshot().containers.isEmpty || !store.snapshot().networks.isEmpty,
            ContinuousClock.now < deadline
        {
            try await Task.sleep(for: .seconds(1))
        }
        #expect(store.snapshot().containers.isEmpty, "Ryuk left containers behind")
        #expect(store.snapshot().networks.isEmpty, "Ryuk left networks behind")
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}
