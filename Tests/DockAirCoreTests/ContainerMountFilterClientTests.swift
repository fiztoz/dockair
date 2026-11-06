import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func containerMountFiltersDockerClient() async throws {
    try await withContainerSizeFixture { f in
        let records = try await mountFilterFixtureRecords(f)
        await f.runtime.holdProcess(ControlledProcess())
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
        environment["DOCKER_CONFIG"] = f.store.directory + "/docker-config"
        try privateDirectory(environment["DOCKER_CONFIG"]!)
        let binary = try executablePath("docker")
        let server = try await GatewayServer.start(gateway: f.gateway, socket: f.store.directory + "/docker.sock")
        environment["DOCKER_HOST"] = "unix://" + server.socket
        let docker = ProcessRunner(binary: binary, environment: environment)
        func names(_ args: [String]) async throws -> [String] {
            let result = try await docker.run(["ps"] + args + ["--format", "{{.Names}}"])
            try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
            return String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
        }
        do {
            #expect(try await names(["--filter", "volume=cache"]) == ["named"])
            #expect(try await names(["--all", "--filter", "volume=cache"]) == ["missing", "both", "named"])
            #expect(try await names(["--all", "--filter", "volume=/fixture/workspace"]) == ["both", "bind"])
            #expect(try await names(["--all", "--filter", "volume=/data"]) == ["missing", "named"])
            #expect(try await names(["--all", "--filter", "volume=/fixture/volumes/cache/_data"]).isEmpty)
            #expect(try await names(["--all", "--filter", "volume=cach"]).isEmpty)
            #expect(
                try await names(["--all", "--filter", "volume=cache", "--filter", "volume=/work"]) == [
                    "missing", "both", "bind", "named",
                ])
            #expect(try await names(["--filter", "status=created", "--filter", "volume=cache"]) == ["both"])
            #expect(
                try await names([
                    "--last", "1", "--size", "--filter", "before=missing", "--filter", "volume=cache", "--filter",
                    "label=group=chosen",
                ]) == ["both"])
            #expect(await f.runtime.containerSizeQueries == [records["both"]!.runtimeName])
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }
}
