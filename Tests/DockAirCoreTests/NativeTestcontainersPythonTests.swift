import Foundation
import Testing

@testable import DockAirCore

/// Runs examples/testcontainers-python (Testcontainers for Python 4.15 on the Docker SDK for
/// Python 7.2) against a private gateway with its defaults, including Ryuk 0.8.1, then checks
/// that the session left no container, network or volume.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_TESTCONTAINERS"] == "1"))
func nativeTestcontainersPython() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    let example = root + "/examples/testcontainers-python"
    let uv = try executablePath("uv")
    let runtime = try await NativeRuntime()
    _ = try await runtime.image(containerDiffHelperImage)
    try await runtime.verifyDiffHelperPrerequisites()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    // Testcontainers for Python also reads TC_* and RYUK_* settings.
    var environment = ProcessInfo.processInfo.environment.filter { variable in
        !["DOCKER_", "TESTCONTAINERS_", "TC_", "RYUK_"].contains { variable.key.hasPrefix($0) }
    }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["PYTHONDONTWRITEBYTECODE"] = "1"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    // docker-py sends every saved login with a classic build. The file also keeps it from reading
    // ~/.docker/config.json (docker/utils/config.py find_config_file).
    let login = Data("fixture:unused".utf8).base64EncodedString()
    let saved: JSON = ["auths": ["registry.invalid": ["auth": .string(login)]]]
    try saved.data().write(to: URL(fileURLWithPath: environment["DOCKER_CONFIG"]! + "/config.json"))
    @Sendable func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
    }
    do {
        let result = try await ProcessRunner(binary: uv, environment: environment).run(
            ["run", "--locked", "--directory", example, "pytest", "-v", "--basetemp", directory + "/pytest"],
            timeout: .seconds(1200))
        let output = String(decoding: result.stdout + result.stderr, as: UTF8.self)
        #expect(result.code == 0, "\(output.suffix(20000))")
        #expect(output.contains("17 passed") && !output.contains("failed"), "\(output.suffix(20000))")
        // Each test removes what it started, and Python removes its own Ryuk on exit.
        let deadline = ContinuousClock.now + .seconds(60)
        while !store.snapshot().containers.isEmpty || !store.snapshot().networks.isEmpty,
            ContinuousClock.now < deadline
        {
            try await Task.sleep(for: .seconds(1))
        }
        #expect(store.snapshot().containers.isEmpty, "the session left containers behind")
        #expect(store.snapshot().networks.isEmpty, "the session left networks behind")
        #expect(store.snapshot().volumes.isEmpty, "the session left volumes behind")
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}
