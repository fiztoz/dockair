import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeDockerAutomaticRemoval() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let name = "dockair-auto-remove-" + newID().prefix(10)
    func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
    }
    do {
        let result = try await docker.run(
            [
                "run", "--rm", "--name", String(name), "--network", "none", "--memory", "256m", "--cpus", "1",
                "-v", "/anonymous", "alpine:3.22", "sh", "-c", "printf auto-remove-output; exit 17",
            ], timeout: .seconds(30))
        #expect(result.code == 17, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self) == "auto-remove-output")
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline && !store.snapshot().containers.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(store.snapshot().containers.isEmpty)
        #expect(store.snapshot().volumes.isEmpty)
        #expect(try await runtime.containers().allSatisfy { $0["id"].string != name })
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}
