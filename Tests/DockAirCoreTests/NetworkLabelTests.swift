import Foundation
import Testing

@testable import DockAirCore

/// testcontainers-go labels its networks `org.testcontainers.sessionId`. Docker accepts any
/// label key; Apple accepts only lowercase ones, so the labels stay in DockAir's record.
@Test(.enabled(if: (try? executablePath("docker")) != nil))
func networkLabelKeysDockerClient() async throws {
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
        _ = try await output(["network", "create", "--label", "org.testcontainers.sessionId=abc", "tcnet"])
        #expect(
            try await output(["network", "inspect", "-f", "{{json .Labels}}", "tcnet"])
                == "{\"org.testcontainers.sessionId\":\"abc\"}\n")
        #expect(
            try await output(["network", "ls", "-q", "--filter", "label=org.testcontainers.sessionId=abc"])
                .split(separator: "\n").count == 1)
        let native = await runtime.networkRecords["tcnet"]?["configuration"]["labels"]
        #expect(native?.object.keys.sorted() == ["io.dockair.id"])
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
