import Foundation
import Testing

@testable import DockAirCore

/// docker-java (Testcontainers for Java) accepts a pull only if its last status is one of
/// Moby's: `Downloaded newer image` or `Image is up to date`.
@Test(.enabled(if: (try? executablePath("docker")) != nil))
func pullFinalStatusDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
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
        #expect(try await output(["pull", "alpine:3.22"]).contains("Status: Image is up to date for alpine:3.22\n"))
        await runtime.setPullReplacesImage(true)
        #expect(try await output(["pull", "alpine:3.22"]).contains("Status: Downloaded newer image for alpine:3.22\n"))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
