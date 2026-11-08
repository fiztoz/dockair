import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func containerTaskAndIsolationFiltersDockerClient() async throws {
    try await withContainerSizeFixture { f in
        _ = try await networkFilterFixtureRecords(f)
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
            let all = try await names(["--all"])
            #expect(all.count == 8)
            #expect(try await names(["--all", "--filter", "is-task=true"]).isEmpty)
            #expect(try await names(["--all", "--filter", "is-task=false"]) == all)
            #expect(try await names(["--all", "--filter", "isolation=hyperv"]) == all)
            #expect(
                try await names(["--filter", "is-task=false", "--filter", "isolation=default"]) == ["bridge-running"])
            #expect(
                try await names(["--last", "2", "--filter", "is-task=0", "--filter", "network=bridge"]) == [
                    "legacy", "bridge-stopped",
                ])
            let rejected = try await docker.run(["ps", "--all", "--filter", "is-task=yes"])
            #expect(rejected.code != 0)
            #expect(String(decoding: rejected.stderr, as: UTF8.self).contains("invalid filter 'is-task=[yes]'"))
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }
}
