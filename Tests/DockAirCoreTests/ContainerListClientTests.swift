import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func containerListDockerClient() async throws {
    try await withContainerSizeFixture { f in
        _ = try await listFixtureRecords(f)
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
        environment["DOCKER_CONFIG"] = f.store.directory + "/docker-config"
        try privateDirectory(environment["DOCKER_CONFIG"]!)
        let binary = try executablePath("docker")
        let server = try await GatewayServer.start(gateway: f.gateway, socket: f.store.directory + "/docker.sock")
        environment["DOCKER_HOST"] = "unix://" + server.socket
        let docker = ProcessRunner(binary: binary, environment: environment)
        func names(_ args: [String]) async throws -> [String] {
            let result = try await docker.run(["ps"] + args + ["--format", "{{.Names}}"])
            #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
            return String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
        }
        do {
            #expect(try await names([]) == ["oldest"])
            #expect(try await names(["--all"]) == ["newest", "middle", "oldest"])
            #expect(try await names(["--latest"]) == ["newest"])
            #expect(try await names(["--last", "2"]) == ["newest", "middle"])
            #expect(try await names(["--last", "0"]) == ["oldest"])
            #expect(try await names(["--last", "1", "--filter", "label=group=chosen"]) == ["middle"])
            #expect(try await names(["--last", "1", "--size"]) == ["newest"])
            #expect(await f.runtime.containerSizeQueries == ["newest"])
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }
}
