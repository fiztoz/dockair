import Foundation
import Testing

@testable import DockAirCore

/// Explicit opt-in: one DockAir network with its DNS helper and three records,
/// one started briefly on the default bridge.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_CONTAINER_NETWORK_FILTERS"] == "1"))
func nativeDockerContainerNetworkFilters() async throws {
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
    let networkName = "dockair-filter-net-" + newID().prefix(12)
    let bridgedName = "dockair-bridged-" + newID().prefix(12)
    let isolatedName = "dockair-isolated-" + newID().prefix(12)
    let networkedName = "dockair-networked-" + newID().prefix(12)
    func names(_ args: [String]) async throws -> [String] {
        let result = try await docker.run(["ps"] + args + ["--format", "{{.Names}}"])
        try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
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
        for network in store.snapshot().networks.values {
            _ = try? await docker.run(["network", "rm", network["ID"].string], timeout: .seconds(60))
        }
        for network in store.snapshot().networks.values {
            try? await gateway.removeServiceDNS(network)
            try? await runtime.deleteNetwork(network["Name"].string)
        }
        await server.stop()
    }
    do {
        let network = try await docker.run(["network", "create", String(networkName)], timeout: .seconds(60))
        try #require(network.code == 0, "\(String(decoding: network.stderr, as: UTF8.self))")
        let networkID = try #require(
            store.snapshot().networks.values.first { $0["Name"].string == String(networkName) }?["ID"].string)
        for (name, mode) in [(bridgedName, nil), (isolatedName, "none"), (networkedName, String(networkName))] {
            var args = ["create", "--pull=never", "--name", String(name), "--memory", "256m", "--cpus", "1"]
            if let mode { args += ["--network", mode] }
            let created = try await docker.run(args + ["alpine:3.22", "sleep", "300"], timeout: .seconds(90))
            try #require(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
        }
        let networked = try store.container(String(networkedName))
        let native = try await runtime.container(networked.runtimeName)
        #expect(native["status"]["networks"].array.isEmpty)
        #expect(native["configuration"]["networks"].array.map { $0["network"].string } == [String(networkName)])
        for value in [String(networkName), networkID, String(networkID.prefix(12))] {
            #expect(try await names(["--all", "--filter", "network=" + value]) == [String(networkedName)])
        }
        for value in [String(networkName.dropLast()), String(networkName).uppercased(), "default"] {
            #expect(try await names(["--all", "--filter", "network=" + value]).isEmpty)
        }
        for value in ["bridge", "dockair-default"] {
            #expect(try await names(["--all", "--filter", "network=" + value]) == [String(bridgedName)])
        }
        #expect(try await names(["--all", "--filter", "network=none"]) == [String(isolatedName)])
        #expect(
            try await names(["--all", "--filter", "network=none", "--filter", "network=" + networkName]) == [
                String(networkedName), String(isolatedName),
            ])
        #expect(try await names(["--filter", "network=bridge"]).isEmpty)
        #expect(
            try await names(["--filter", "status=created", "--filter", "network=" + networkID.prefix(12)]) == [
                String(networkedName)
            ])
        #expect(try await names(["--last", "1", "--filter", "network=bridge"]) == [String(bridgedName)])
        for record in store.snapshot().containers.values {
            #expect(try await runtime.container(record.runtimeName)["status"]["state"] == "stopped")
            #expect(record.observedStart == nil)
        }
        // Never-started records still list and inspect their configured endpoints.
        let listed = try await docker.run(["ps", "--all", "--format", "{{.Names}} {{.Networks}}"])
        #expect(
            String(decoding: listed.stdout, as: UTF8.self)
                == "\(networkedName) \(networkName)\n\(isolatedName) none\n\(bridgedName) bridge\n")
        func endpoint(_ name: String, _ network: String) async throws -> JSON {
            let result = try await docker.run(["inspect", "-f", "{{json .NetworkSettings.Networks}}", name])
            try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
            return try JSON.decode(result.stdout)[network]
        }
        #expect(try await endpoint(networkedName, String(networkName))["NetworkID"].string == networkID)
        #expect(try await endpoint(isolatedName, "none")["NetworkID"] == "")
        let stopped = try await endpoint(bridgedName, "bridge")
        #expect(stopped["NetworkID"] == "dockair-default" && stopped["IPAddress"] == "" && stopped["EndpointID"] == "")
        // A live run fills the same endpoint, and Apple's stop clears only live data.
        let started = try await docker.run(["start", bridgedName], timeout: .seconds(60))
        try #require(started.code == 0, "\(String(decoding: started.stderr, as: UTF8.self))")
        let bridged = try store.container(bridgedName)
        var live = try await endpoint(bridgedName, "bridge")
        for _ in 0..<20 where live["IPAddress"].string.isEmpty {
            try await Task.sleep(for: .milliseconds(250))
            live = try await endpoint(bridgedName, "bridge")
        }
        #expect(live["NetworkID"] == "dockair-default" && live["EndpointID"].string == bridged.id)
        #expect(live["IPAddress"].string.hasPrefix("192.168.") && live["IPPrefixLen"].int > 0)
        #expect(try await names(["--filter", "network=bridge"]) == [bridgedName])
        let stoppedRun = try await docker.run(["stop", "-t", "1", bridgedName], timeout: .seconds(60))
        try #require(stoppedRun.code == 0, "\(String(decoding: stoppedRun.stderr, as: UTF8.self))")
        #expect(try await runtime.container(bridged.runtimeName)["status"]["networks"].array.isEmpty)
        let exited = try await endpoint(bridgedName, "bridge")
        #expect(exited["NetworkID"] == "dockair-default" && exited["IPAddress"] == "" && exited["EndpointID"] == "")
        #expect(try await names(["--filter", "network=bridge"]).isEmpty)
        #expect(try await names(["--all", "--filter", "network=bridge"]) == [bridgedName])
        let removed = try await docker.run(
            ["rm", String(bridgedName), String(isolatedName), String(networkedName)], timeout: .seconds(30))
        #expect(removed.code == 0 && store.snapshot().containers.isEmpty)
        let removedNetwork = try await docker.run(["network", "rm", String(networkName)], timeout: .seconds(60))
        #expect(removedNetwork.code == 0 && store.snapshot().networks.isEmpty)
        #expect(try await runtime.containers().allSatisfy { $0["id"].string != serviceDNSName(networkID) })
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}
