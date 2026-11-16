import Foundation
import Testing

@testable import DockAirCore

/// Moby reports a process that cannot start, such as a missing `/bin/sh`, as exit code 126
/// with the error on stdout. testcontainers-go's port check treats 126 as "no shell" and
/// otherwise retries until Ryuk, which has no shell, times out.
@Test(.enabled(if: (try? executablePath("docker")) != nil))
func execStartFailureDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        #expect(try await docker.run(["run", "-d", "--name", "web", "alpine:3.22", "sleep", "60"]).code == 0)
        let failed = try await docker.run(["exec", "web", "fixture-start-failure"])
        #expect(failed.code == 126)
        #expect(String(decoding: failed.stdout, as: UTF8.self).contains("fixture startup failed"))
        let succeeded = try await docker.run(["exec", "web", "true"])
        #expect(succeeded.code == 0, "\(String(decoding: succeeded.stderr, as: UTF8.self))")
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
