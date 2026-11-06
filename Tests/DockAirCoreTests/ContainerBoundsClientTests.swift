import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func containerBoundsDockerClient() async throws {
    try await withContainerSizeFixture { f in
        let records = try await listFixtureRecords(f)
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
            #expect(try await names(["--all", "--filter", "before=middle"]) == ["oldest"])
            #expect(try await names(["--all", "--filter", "since=" + records[1].id]) == ["newest"])
            #expect(
                try await names(["--all", "--filter", "before=/MIDDLE", "--filter", "before=" + records[1].id]) == [
                    "oldest"
                ])
            #expect(try await names(["--all", "--filter", "before=newest", "--filter", "since=oldest"]) == ["middle"])
            #expect(try await names(["--all", "--filter", "before=middle", "--filter", "since=middle"]).isEmpty)
            #expect(try await names(["--filter", "since=oldest"]).isEmpty)
            #expect(
                try await names([
                    "--last", "1", "--size", "--filter", "before=newest", "--filter", "label=group=chosen",
                ]) == ["middle"])
            #expect(await f.runtime.containerSizeQueries == [records[1].runtimeName])
            for (arguments, text) in [
                (["--filter", "before=missing"], "No such container"),
                (["--filter", "before=middle", "--filter", "before=newest"], "single container"),
            ] {
                let result = try await docker.run(["ps", "--all"] + arguments)
                #expect(result.code != 0)
                #expect(String(decoding: result.stderr, as: UTF8.self).contains(text))
            }
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }
}
