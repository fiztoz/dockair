import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func containerNetworkFiltersDockerClient() async throws {
    try await withContainerSizeFixture { f in
        let records = try await networkFilterFixtureRecords(f)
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
            #expect(try await names(["--filter", "network=bridge"]) == ["bridge-running"])
            #expect(
                try await names(["--all", "--filter", "network=bridge"]) == [
                    "legacy", "bridge-stopped", "bridge-running",
                ])
            #expect(try await names(["--all", "--filter", "network=frontend"]) == ["multi", "frontend"])
            #expect(
                try await names(["--all", "--filter", "network=" + networkFilterBackendID.prefix(12)]) == [
                    "missing", "multi",
                ])
            #expect(try await names(["--all", "--filter", "network=none"]) == ["isolated"])
            #expect(try await names(["--all", "--filter", "network=front"]).isEmpty)
            #expect(
                try await names(["--all", "--filter", "network=none", "--filter", "network=apple-net"]) == [
                    "unmanaged", "isolated",
                ])
            #expect(try await names(["--filter", "status=created", "--filter", "network=backend"]) == ["multi"])
            #expect(
                try await names([
                    "--last", "1", "--size", "--filter", "before=missing", "--filter", "network=1", "--filter",
                    "label=group=chosen",
                ]) == ["multi"])
            #expect(await f.runtime.containerSizeQueries == [records["multi"]!.runtimeName])
            // The CLI joins network keys in map order, so compare sets.
            let listed = try await docker.run(["ps", "--all", "--format", "{{.Names}} {{.Networks}}"])
            try #require(listed.code == 0, "\(String(decoding: listed.stderr, as: UTF8.self))")
            let columns = String(decoding: listed.stdout, as: UTF8.self).split(separator: "\n").map {
                $0.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false).map(String.init) + [""]
            }
            #expect(columns.map { $0[0] } == records.values.sorted { $0.created > $1.created }.map(\.name))
            let networks = Dictionary(
                columns.map { ($0[0], Set($0[1].split(separator: ","))) }, uniquingKeysWith: { first, _ in first })
            #expect(
                networks == [
                    "missing": ["backend"], "unmanaged": ["apple-net"], "multi": ["backend", "frontend"],
                    "frontend": ["frontend"], "isolated": ["none"], "legacy": ["bridge"], "bridge-stopped": ["bridge"],
                    "bridge-running": ["bridge"],
                ])
            let inspected = try await docker.run([
                "inspect", "-f", "{{.NetworkSettings.Networks.bridge.NetworkID}}|{{.NetworkSettings.IPAddress}}|",
                "bridge-stopped", "bridge-running",
            ])
            #expect(
                String(decoding: inspected.stdout, as: UTF8.self)
                    == "dockair-default||\ndockair-default|192.168.64.9|\n")
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }
}
