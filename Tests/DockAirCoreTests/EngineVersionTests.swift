import Foundation
import Testing

@testable import DockAirCore

/// Testcontainers for Java fails with "Docker server version should be at least 1.6.0" when
/// `/info` ServerVersion is DockAir's own 0.21.0. Moby reports the engine release in both places.
@Test(.enabled(if: (try? executablePath("docker")) != nil))
func engineVersionDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: FixtureRuntime()), socket: directory + "/docker.sock")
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
        #expect(try await output(["info", "--format", "{{.ServerVersion}}"]) == "26.1.0\n")
        #expect(
            try await output([
                "version", "--format", "{{.Server.Version}} {{.Server.APIVersion}} {{.Server.Platform.Name}}",
            ])
                == "26.1.0 1.45 DockAir\n")
        let components = try await output(["version", "--format", "{{json .Server.Components}}"])
        let parsed = try JSON.decode(Data(components.utf8)).array.map { "\($0["Name"].string) \($0["Version"].string)" }
        #expect(parsed == ["Engine 26.1.0", "DockAir \(dockAirVersion)"])
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
