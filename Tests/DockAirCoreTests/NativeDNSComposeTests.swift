import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeServiceDNSAndCompose() async throws {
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
    let cliConfig = (try? JSON.decode(Data(contentsOf: URL(fileURLWithPath: originalConfig + "/config.json")))) ?? [:]
    try JSON.object([
        "cliPluginsExtraDirs": .strings([originalConfig + "/cli-plugins"] + cliConfig["cliPluginsExtraDirs"].strings)
    ])
    .data().write(to: URL(fileURLWithPath: environment["DOCKER_CONFIG"]! + "/config.json"))
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let project = "dockair-dns-" + newID().prefix(8)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let compose = [
        "compose", "-p", String(project), "-f", root.appendingPathComponent("examples/compose-dns/compose.yaml").path,
    ]
    let otherNetwork = project + "-other"
    let other = project + "-isolated"
    let replica = project + "-replica"

    @Sendable func call(_ arguments: [String], code: Int32 = 0) async throws -> String {
        let result = try await docker.run(arguments, timeout: .seconds(120))
        guard result.code == code else {
            throw APIError(
                500,
                "docker \(arguments.joined(separator: " ")) returned \(result.code): \(String(decoding: result.stdout + result.stderr, as: UTF8.self))"
            )
        }
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    @Sendable func eventually(_ arguments: [String], containing text: String, code: Int32 = 0) async throws -> String {
        var last = ""
        for _ in 0..<40 {
            // A slow attempt on a loaded host is a failed attempt, not a failed test.
            let result: CommandResult
            do { result = try await docker.run(arguments, timeout: .seconds(8)) } catch is DeadlineExceeded {
                last = "attempt exceeded 8 s"
                continue
            }
            last = String(decoding: result.stdout + result.stderr, as: UTF8.self)
            if result.code == code && last.contains(text) { return last }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw APIError(500, "DNS did not converge for \(arguments): \(last)")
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
        FileHandle.standardError.write(Data("Checking Compose service DNS and recovery\n".utf8))
        _ = try await call(compose + ["up", "-d", "--wait", "--wait-timeout", "45"])
        let originalIDs = try await call(compose + ["ps", "-q"])
        let reader = try await call(compose + ["ps", "-q", "reader"])
        let web = try await call(compose + ["ps", "-q", "web"])
        #expect(try await call(["exec", reader, "wget", "-qO-", "http://api.internal:8080/"]) == "dns-ready")
        #expect(try await call(["inspect", "-f", "{{json .NetworkSettings.Networks}}", web]).contains("api.internal"))
        _ = try await call(compose + ["up", "-d", "--wait", "--wait-timeout", "45"])
        #expect(try await call(compose + ["ps", "-q"]) == originalIDs)

        _ = try await call(["network", "create", "--internal", String(otherNetwork)])
        _ = try await call([
            "run", "-d", "--name", String(other), "--memory", "256m", "--cpus", "1", "--network", String(otherNetwork),
            "--network-alias", "web", "--network-alias", "private.internal", "python:3.12-alpine", "sh", "-c",
            "mkdir -p /www; echo isolated > /www/index.html; exec python3 -m http.server 8080 --directory /www",
        ])
        _ = try await eventually(["exec", String(other), "wget", "-qO-", "http://web:8080/"], containing: "isolated")
        #expect(try await call(["exec", reader, "wget", "-qO-", "http://web:8080/"]) == "dns-ready")
        _ = try await eventually(["exec", reader, "nslookup", "private.internal"], containing: "NXDOMAIN", code: 1)

        let network = try #require(store.snapshot().networks.values.first { $0["Name"].string == project + "_default" })
        _ = try await call([
            "run", "-d", "--name", String(replica), "--memory", "256m", "--cpus", "1", "--network",
            network["Name"].string, "--network-alias", "web", "alpine:3.22", "sleep", "300",
        ])
        let replicaIP = try await call(["inspect", "-f", "{{.NetworkSettings.IPAddress}}", String(replica)])
        let webIP = try await call(["inspect", "-f", "{{.NetworkSettings.IPAddress}}", web])
        let shared = try await eventually(["exec", reader, "nslookup", "web"], containing: replicaIP)
        #expect(shared.contains(webIP))
        _ = try await call(["rm", "-f", String(replica)])
        _ = try await call(["stop", "-t", "1", web])
        _ = try await eventually(["exec", reader, "nslookup", "web"], containing: "NXDOMAIN", code: 1)
        _ = try await call(["start", web])
        _ = try await eventually(["exec", reader, "wget", "-qO-", "http://web:8080/"], containing: "dns-ready")

        let helper = serviceDNSName(network["ID"].string)
        let previousHelperIP = try await runtime.container(helper)["status"]["networks"].array[0]["ipv4Address"].string
        let helperAddress = String(previousHelperIP.split(separator: "/")[0])
        let tcp = try await ProcessRunner(binary: "/usr/bin/dig").run(
            ["+tcp", "@" + helperAddress, "web", "+short", "+time=2", "+tries=1"], timeout: .seconds(5))
        #expect(tcp.code == 0 && !tcp.stdout.isEmpty)
        let aaaa = try await ProcessRunner(binary: "/usr/bin/dig").run(
            ["@" + helperAddress, "web", "AAAA", "+time=2", "+tries=1"], timeout: .seconds(5))
        #expect(aaaa.code == 0 && String(decoding: aaaa.stdout, as: UTF8.self).contains("status: NOERROR"))
        #expect(String(decoding: aaaa.stdout, as: UTF8.self).contains("ANSWER: 0"))
        _ = try await eventually(["exec", reader, "nslookup", "example.com"], containing: "Name:")
        try await runtime.stop(helper, seconds: 1, signal: nil)
        _ = try await eventually(["exec", reader, "wget", "-qO-", "http://web:8080/"], containing: "dns-ready")
        let recoveredHelper = try await runtime.container(helper)
        let recoveredHelperIP = recoveredHelper["status"]["networks"].array[0]["ipv4Address"].string
        #expect(previousHelperIP != recoveredHelperIP)
        let resolver = try await call(["exec", reader, "cat", "/etc/resolv.conf"])
        #expect(resolver.contains(String(recoveredHelperIP.split(separator: "/")[0])))
        _ = try await call(["exec", "--user", "0", reader, "sh", "-c", "echo corrupted > /etc/resolv.conf"], code: 1)

        await server.stop()
        let recoveredGateway = Gateway(store: store, runtime: runtime)
        let recoveredServer = try await GatewayServer.start(gateway: recoveredGateway, socket: socket)
        do {
            #expect(
                try await runtime.container(helper)["status"]["startedDate"] == recoveredHelper["status"]["startedDate"]
            )
            #expect(try await call(["exec", reader, "wget", "-qO-", "http://web:8080/"]) == "dns-ready")
            _ = try await call(compose + ["stop", "-t", "1"])
            _ = try await call(compose + ["start", "--wait", "--wait-timeout", "45"])
            #expect(try await call(["exec", reader, "wget", "-qO-", "http://web:8080/"]) == "dns-ready")
            _ = try await call(compose + ["up", "-d", "--force-recreate", "--wait", "--wait-timeout", "45"])
            #expect(try await call(compose + ["ps", "-q"]) != originalIDs)
            #expect(
                try await call(compose + ["exec", "-T", "reader", "wget", "-qO-", "http://api.internal:8080/"])
                    == "dns-ready")
            _ = try await call(compose + ["down", "-t", "1"])
            _ = try await call(["rm", "-f", String(other)])
            _ = try await call(["network", "rm", String(otherNetwork)])
            #expect(store.snapshot().containers.isEmpty && store.snapshot().networks.isEmpty)
            #expect(
                try await runtime.containers().allSatisfy {
                    !$0["id"].string.hasPrefix(serviceDNSName(network["ID"].string))
                })
            await recoveredServer.stop()
        } catch {
            await recoveredServer.stop()
            throw error
        }
        await cleanup()
    } catch {
        for network in store.snapshot().networks.values where network["ServiceDNS"].bool {
            let config = store.directory + "/dns/" + network["ID"].string + "/Corefile"
            if let data = try? Data(contentsOf: URL(fileURLWithPath: config)) { FileHandle.standardError.write(data) }
            if let log = try? await runtime.logs(serviceDNSName(network["ID"].string)) {
                if let data = try? log.readToEnd() { FileHandle.standardError.write(data) }
                try? log.close()
            }
        }
        for record in store.snapshot().containers.values {
            let result = try? await docker.run(
                ["inspect", "-f", "{{json .State.Health}} {{json .NetworkSettings.Networks}}", record.id],
                timeout: .seconds(5))
            if let result { FileHandle.standardError.write(result.stdout + result.stderr) }
            if record.name.contains("reader") {
                let result = try? await docker.run(["exec", record.id, "nslookup", "web"], timeout: .seconds(8))
                if let result { FileHandle.standardError.write(result.stdout + result.stderr) }
            }
        }
        await cleanup()
        throw error
    }
}
