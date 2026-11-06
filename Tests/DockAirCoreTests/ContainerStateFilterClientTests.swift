import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func containerStateFiltersDockerClient() async throws {
    try await withContainerSizeFixture { f in
        let records = try await stateFilterFixtureRecords(f)
        // HTTP startup reconciles snapshots: keep the live fixture process live.
        // The pending restart fixture is still in native teardown, so its known
        // exit remains projected as restarting without scheduling a fake restart.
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
            #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
            return String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
        }
        do {
            #expect(try await names(["--filter", "status=created"]) == ["created"])
            #expect(try await names(["--filter", "exited=7"]).isEmpty)
            let sevens = try await names(["--all", "--filter", "exited=7"])
            #expect(sevens == ["finishing", "dead", "failure"])
            let combined = try await names(["--all", "--filter", "exited=0", "--filter", "exited=7"])
            #expect(combined == ["finishing", "dead", "failure", "success"])
            let exited = try await names(["--filter", "status=exited", "--filter", "exited=7"])
            #expect(exited == ["finishing", "failure"])
            #expect(try await names(["--filter", "status=created", "--filter", "status=dead"]) == ["dead", "created"])
            #expect(try await names(["--all", "--filter", "exited=-1"]).isEmpty)
            #expect(
                try await names(["--last", "1", "--size", "--filter", "exited=7", "--filter", "label=group=chosen"])
                    == ["failure"])
            #expect(await f.runtime.containerSizeQueries == [records["failure"]!.runtimeName])
            for filter in ["exited=bad", "status=stopped"] {
                let result = try await docker.run(["ps", "--filter", filter])
                #expect(result.code != 0)
                #expect(String(decoding: result.stderr, as: UTF8.self).contains("invalid filter"))
            }
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }
}
