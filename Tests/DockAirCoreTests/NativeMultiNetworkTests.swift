import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeMultipleNetworksAndCompose() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let socket = directory + "/docker.sock"
    let server = try await GatewayServer.start(gateway: gateway, socket: socket)
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let originalConfig =
        ProcessInfo.processInfo.environment["DOCKER_CONFIG"]
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".docker").path
    let config = (try? JSON.decode(Data(contentsOf: URL(fileURLWithPath: originalConfig + "/config.json")))) ?? [:]
    try JSON.object([
        "cliPluginsExtraDirs": .strings([originalConfig + "/cli-plugins"] + config["cliPluginsExtraDirs"].strings)
    ]).data().write(to: URL(fileURLWithPath: environment["DOCKER_CONFIG"]! + "/config.json"))
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let project = "dockair-multinet-" + String(newID().prefix(8))
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let compose = [
        "compose", "-p", project, "-f", root.appendingPathComponent("examples/compose-multinet/compose.yaml").path,
    ]

    @Sendable func call(_ arguments: [String], code: Int32 = 0) async throws -> String {
        let result = try await docker.run(arguments, timeout: .seconds(120))
        guard result.code == code else {
            throw APIError(
                500,
                "docker \(arguments.joined(separator: " ")) returned \(result.code): \(String(decoding: result.stdout + result.stderr, as: UTF8.self))"
            )
        }
        return String(decoding: code == 0 ? result.stdout : result.stdout + result.stderr, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    @Sendable func fetch(_ client: String, host: String, expected: String) async throws {
        var last = ""
        for _ in 0..<40 {
            // A slow attempt on a loaded host is a failed attempt, not a failed test.
            let result: CommandResult
            do {
                result = try await docker.run(
                    ["exec", client, "wget", "-T", "2", "-qO-", "http://\(host):8080/"], timeout: .seconds(8))
            } catch is DeadlineExceeded {
                last = "attempt exceeded 8 s"
                continue
            }
            last = String(decoding: result.stdout + result.stderr, as: UTF8.self)
            if result.code == 0 && last.trimmingCharacters(in: .whitespacesAndNewlines) == expected { return }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw APIError(500, "multi-network HTTP/DNS did not recover: \(host): \(last)")
    }
    @Sendable func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
        for network in store.snapshot().networks.values {
            try? await gateway.removeServiceDNS(network)
            try? await runtime.deleteNetwork(network["Name"].string)
        }
    }
    do {
        FileHandle.standardError.write(Data("Checking Compose with two networks and client-scoped DNS\n".utf8))
        _ = try await call(compose + ["up", "-d", "--wait", "--wait-timeout", "60"])
        let ids = try await call(compose + ["ps", "-q"])
        let client = try await call(compose + ["ps", "-q", "client"])
        let web = try await call(compose + ["ps", "-q", "web"])
        let api = try await call(compose + ["ps", "-q", "api"])
        let record = try store.container(client)
        let resolver = try #require(record.serviceDNSPath)
        let endpointText = try await call(["inspect", "-f", "{{json .NetworkSettings.Networks}}", client])
        let endpoints = try JSON.decode(Data(endpointText.utf8))
        #expect(Set(endpoints.object.keys) == [project + "_front", project + "_back"])
        #expect(endpoints.object.values.allSatisfy { !$0["IPAddress"].isEmpty && !$0["NetworkID"].isEmpty })
        #expect(try await runtime.container(record.runtimeName)["status"]["networks"].array.count == 2)
        try await fetch(client, host: "frontend.internal", expected: "frontend-ready")
        try await fetch(client, host: "backend.internal", expected: "backend-ready")
        #expect(try await call(["exec", web, "nslookup", "backend.internal"], code: 1).contains("NXDOMAIN"))
        #expect(try await call(["exec", api, "nslookup", "frontend.internal"], code: 1).contains("NXDOMAIN"))
        let webIP = try await call(["inspect", "-f", "{{.NetworkSettings.IPAddress}}", web])
        let apiIP = try await call(["inspect", "-f", "{{.NetworkSettings.IPAddress}}", api])
        let shared = try await call(["exec", client, "nslookup", "shared.internal"])
        #expect(shared.contains(webIP) && shared.contains(apiIP))
        let frontOnly = try await call(["exec", web, "nslookup", "shared.internal"])
        #expect(frontOnly.contains(webIP) && !frontOnly.contains(apiIP))
        _ = try await call(compose + ["up", "-d", "--wait", "--wait-timeout", "60"])
        #expect(try await call(compose + ["ps", "-q"]) == ids)
        #expect(try await call(["network", "connect", project + "_back", web], code: 1).contains("recreate"))
        #expect(try await call(["network", "disconnect", project + "_front", web], code: 1).contains("recreate"))
        #expect(try await call(["inspect", "-f", "{{json .NetworkSettings.Networks}}", client]) == endpointText)
        #expect(try await call(["network", "rm", project + "_back"], code: 1).contains("in use"))

        let network = try #require(primaryServiceDNSNetwork(record, networks: store.snapshot().networks))
        let helper = serviceDNSName(network["ID"].string)
        let helperStart = try await runtime.container(helper)["status"]["startedDate"]
        let helpers = store.snapshot().networks.values.map { serviceDNSName($0["ID"].string) }
        await server.stop()
        let recovered = Gateway(store: store, runtime: runtime)
        let recoveredServer = try await GatewayServer.start(gateway: recovered, socket: socket)
        do {
            #expect(try await runtime.container(helper)["status"]["startedDate"] == helperStart)
            try await runtime.stop(helper, seconds: 1, signal: nil)
            try await fetch(client, host: "frontend.internal", expected: "frontend-ready")
            try await fetch(client, host: "backend.internal", expected: "backend-ready")
            _ = try await call(compose + ["stop", "-t", "1"])
            _ = try await call(compose + ["start", "--wait", "--wait-timeout", "60"])
            try await fetch(client, host: "frontend.internal", expected: "frontend-ready")
            try await fetch(client, host: "backend.internal", expected: "backend-ready")
            _ = try await call(compose + ["down", "-t", "1"])
            #expect(store.snapshot().containers.isEmpty && store.snapshot().networks.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: resolver))
            #expect(try await runtime.containers().allSatisfy { !helpers.contains($0["id"].string) })
            // Exercise the attachment limit with one workload VM.
            let limitNetworks = (0..<4).map { project + "-limit-\($0)" }
            for name in limitNetworks { _ = try await call(["network", "create", name]) }
            let limitName = project + "-limit-client"
            let networkFlags = limitNetworks.flatMap { ["--network", $0] }
            let beforeLimit = try JSON.encode(store.snapshot())
            let limitResources = Set([limitName] + store.snapshot().networks.keys.map(serviceDNSName))
            let beforeNative = Set(try await runtime.containers().map { $0["id"].string }).intersection(limitResources)
            #expect(
                try await call(
                    ["create", "--name", limitName] + networkFlags
                        + ["--network", project + "-excess", "alpine:3.22", "sleep", "300"], code: 1
                ).contains("at most four"))
            #expect(try JSON.encode(store.snapshot()) == beforeLimit)
            #expect(
                Set(try await runtime.containers().map { $0["id"].string }).intersection(limitResources) == beforeNative
            )
            _ = try await call(
                ["run", "-d", "--name", limitName, "--memory", "256m", "--cpus", "1"] + networkFlags
                    + ["alpine:3.22", "sleep", "300"])
            let limitEndpoints = try JSON.decode(
                Data(
                    try await call([
                        "inspect", "-f", "{{json .NetworkSettings.Networks}}", limitName,
                    ]).utf8))
            #expect(limitEndpoints.object.count == 4)
            #expect(Set(limitEndpoints.object.values.map { $0["IPAddress"].string }).count == 4)
            #expect(try await runtime.container(limitName)["status"]["networks"].array.count == 4)
            _ = try await call(["rm", "-f", limitName])
            let anchors = store.snapshot().networks.values.map { (serviceDNSName($0["ID"].string), $0["Name"].string) }
            #expect(anchors.count == 4)
            for (name, network) in anchors {
                let helper = try await runtime.container(name)
                #expect(containerState(helper) == "running")
                #expect(helper["status"]["networks"].array.map { $0["network"].string } == [network])
            }
            for name in limitNetworks { _ = try await call(["network", "rm", name]) }
            #expect(store.snapshot().containers.isEmpty && store.snapshot().networks.isEmpty)
            await recoveredServer.stop()
        } catch {
            await recoveredServer.stop()
            throw error
        }
        await cleanup()
    } catch {
        for network in store.snapshot().networks.values where network["ServiceDNS"].bool {
            let corefile = store.directory + "/dns/" + network["ID"].string + "/Corefile"
            if let bytes = try? Data(contentsOf: URL(fileURLWithPath: corefile)) {
                FileHandle.standardError.write(bytes)
            }
            if let log = try? await runtime.logs(serviceDNSName(network["ID"].string)) {
                if let bytes = try? log.readToEnd() { FileHandle.standardError.write(bytes) }
                try? log.close()
            }
        }
        await cleanup()
        throw error
    }
}
