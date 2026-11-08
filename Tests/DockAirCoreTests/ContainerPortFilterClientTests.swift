import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func containerPortFiltersDockerClient() async throws {
    try await withContainerSizeFixture { f in
        let records = try await portFilterFixtureRecords(f)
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
            #expect(try await names(["--filter", "publish=8080"]) == ["web"])
            #expect(try await names(["--all", "--filter", "publish=8080-8081"]) == ["missing", "web"])
            #expect(try await names(["--all", "--filter", "publish=5353/udp"]) == ["dns"])
            #expect(try await names(["--all", "--filter", "publish=5353"]).isEmpty)
            #expect(try await names(["--all", "--filter", "expose=1-1024"]) == ["missing", "dns", "web"])
            #expect(try await names(["--all", "--filter", "expose=9000"]) == ["exposed"])
            #expect(try await names(["--all", "--filter", "publish=9000"]).isEmpty)
            #expect(
                try await names(["--all", "--filter", "publish=5353/udp", "--filter", "expose=9000"]) == [
                    "exposed", "dns",
                ])
            #expect(try await names(["--filter", "status=created", "--filter", "expose=9000"]) == ["exposed"])
            #expect(
                try await names([
                    "--last", "1", "--size", "--filter", "before=missing", "--filter", "publish=3000", "--filter",
                    "label=group=chosen",
                ]) == ["multi"])
            #expect(await f.runtime.containerSizeQueries == [records["multi"]!.runtimeName])
            let rejected = try await docker.run(["ps", "--all", "--filter", "publish=8080:80"])
            #expect(rejected.code != 0)
            #expect(String(decoding: rejected.stderr, as: UTF8.self).contains("should not contain ':'"))
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }
}
