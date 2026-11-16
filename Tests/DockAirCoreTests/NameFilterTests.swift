import Foundation
import Testing

@testable import DockAirCore

/// testcontainers-go finds a reusable container with the filter `name=^NAME$`. Moby matches
/// name filters against the name with and without its slash (daemon/list.go).
@Test(.enabled(if: (try? executablePath("docker")) != nil))
func anchoredNameFilterDockerClient() async throws {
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
    func output(_ arguments: [String]) async throws -> String {
        let result = try await docker.run(arguments)
        try #require(result.code == 0, "\(arguments): \(String(decoding: result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self)
    }
    do {
        for name in ["tc-reuse", "tc-reuse-other"] {
            _ = try await output(["create", "--name", name, "alpine:3.22", "true"])
        }
        for filter in ["^tc-reuse$", "^/tc-reuse$", "reuse$"] {
            #expect(
                try await output(["ps", "-a", "--format", "{{.Names}}", "--filter", "name=" + filter]) == "tc-reuse\n",
                "\(filter)")
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
