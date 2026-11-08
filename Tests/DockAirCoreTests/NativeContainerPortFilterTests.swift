import Foundation
import Testing

@testable import DockAirCore

/// Explicit opt-in: three never-started records, two with allocated host ports.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_CONTAINER_PORT_FILTERS"] == "1"))
func nativeDockerContainerPortFilters() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    _ = try await runtime.image("alpine:3.22")
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let binary = try executablePath("docker")
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    environment["DOCKER_HOST"] = "unix://" + server.socket
    let docker = ProcessRunner(binary: binary, environment: environment)
    let webName = "dockair-web-" + newID().prefix(12)
    let udpName = "dockair-udp-" + newID().prefix(12)
    let controlName = "dockair-portless-" + newID().prefix(12)
    func names(_ args: [String]) async throws -> [String] {
        let result = try await docker.run(["ps"] + args + ["--format", "{{.Names}}"])
        try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
    }
    func hostPort(_ name: String, _ key: String) throws -> String {
        let record = try store.container(name)
        return try #require(record.config["HostConfig"]["PortBindings"][key].array.first?["HostPort"].string)
    }
    func cleanup() async {
        for record in store.snapshot().containers.values {
            _ = try? await docker.run(["rm", "-f", record.id], timeout: .seconds(30))
            if let native = try? await runtime.container(record.runtimeName),
                native["configuration"]["labels"]["io.dockair.id"].string == record.id
            {
                try? await runtime.delete(record.runtimeName, force: true)
            }
        }
        await server.stop()
    }
    do {
        for (name, ports) in [
            (webName, ["--expose", "9000", "-p", "127.0.0.1::80"]), (udpName, ["-p", "127.0.0.1::53/udp"]),
            (controlName, []),
        ] {
            let created = try await docker.run(
                ["create", "--pull=never", "--name", name, "--memory", "256m", "--cpus", "1"] + ports + [
                    "alpine:3.22", "true",
                ], timeout: .seconds(30))
            try #require(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
        }
        let webPort = try hostPort(webName, "80/tcp")
        let udpPort = try hostPort(udpName, "53/udp")
        for value in [webPort, webPort + "/tcp", "32768-49151"] {
            #expect(try await names(["--all", "--filter", "publish=" + value]) == [webName])
        }
        for value in [udpPort + "/udp", "32768-49151/udp"] {
            #expect(try await names(["--all", "--filter", "publish=" + value]) == [udpName])
        }
        for value in [webPort + "/udp", "80", "9000"] + (udpPort == webPort ? [] : [udpPort]) {
            #expect(try await names(["--all", "--filter", "publish=" + value]).isEmpty)
        }
        for (value, expected) in [("80", [webName]), ("9000", [webName]), ("53/udp", [udpName]), ("53", [])] {
            #expect(try await names(["--all", "--filter", "expose=" + value]) == expected)
        }
        #expect(
            try await names(["--all", "--filter", "publish=" + udpPort + "/udp", "--filter", "expose=9000"]) == [
                udpName, webName,
            ])
        #expect(try await names(["--filter", "publish=" + webPort]).isEmpty)
        #expect(try await names(["--filter", "status=created", "--filter", "expose=53/udp"]) == [udpName])
        #expect(try await names(["--last", "1", "--filter", "expose=80"]) == [webName])
        let rejected = try await docker.run(["ps", "--all", "--filter", "publish=" + webPort + ":80"])
        #expect(rejected.code != 0)
        #expect(String(decoding: rejected.stderr, as: UTF8.self).contains("should not contain ':'"))
        for record in store.snapshot().containers.values {
            #expect(try await runtime.container(record.runtimeName)["status"]["state"] == "stopped")
            #expect(record.observedStart == nil)
        }
        let removed = try await docker.run(["rm", webName, udpName, controlName], timeout: .seconds(30))
        #expect(removed.code == 0 && store.snapshot().containers.isEmpty)
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}
