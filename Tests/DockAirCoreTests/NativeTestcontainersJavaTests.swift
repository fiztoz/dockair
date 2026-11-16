import Foundation
import Testing

@testable import DockAirCore

/// Runs examples/testcontainers-java (Testcontainers for Java 2.0) against a private gateway with
/// its defaults, including privileged Ryuk, then waits for Ryuk to remove what the session created.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_TESTCONTAINERS"] == "1"))
func nativeTestcontainersJava() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    let example = root + "/examples/testcontainers-java"
    _ = try executablePath("java")
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("TESTCONTAINERS_")
    }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    // `withReuse(true)` needs reuse enabled; nothing else is configured.
    environment["TESTCONTAINERS_REUSE_ENABLE"] = "true"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    @Sendable func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
    }
    do {
        let result = try await ProcessRunner(binary: example + "/mvnw", environment: environment).run(
            ["-B", "-f", example + "/pom.xml", "test"], timeout: .seconds(1200))
        let output = String(decoding: result.stdout + result.stderr, as: UTF8.self)
        #expect(result.code == 0, "\(output.suffix(20000))")
        #expect(output.contains("Tests run: 11, Failures: 0, Errors: 0, Skipped: 0"), "\(output.suffix(20000))")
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
