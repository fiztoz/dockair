import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeServiceDNSResolverFileRecovery() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let suffix = String(newID().prefix(10))
    let network = "dockair-dns-probe-" + suffix
    let resolverName = network + "-resolver"
    let clientName = network + "-client"
    @Sendable func cleanup() async {
        try? await runtime.delete(clientName, force: true)
        try? await runtime.delete(resolverName, force: true)
        try? await runtime.deleteNetwork(network)
    }
    do {
        try await runtime.createNetwork(name: network, internalOnly: false, subnet: "", labels: [:])
        try Data(". {\n hosts /dev/null {\n  10.20.30.40 probe\n  ttl 1\n }\n}\n".utf8).write(
            to: URL(fileURLWithPath: directory + "/Corefile"))
        let resolver = ContainerRecord(
            id: newID(), name: resolverName, runtimeName: resolverName, created: nowString(),
            config: [
                "Image": "coredns/coredns:1.14.7", "Entrypoint": ["/coredns"], "Cmd": ["-conf", "/config/Corefile"],
                "User": "0", "HostConfig": ["Memory": 268_435_456, "NanoCpus": 1_000_000_000],
            ], platform: "linux/arm64",
            mounts: [
                ResolvedMount(
                    type: "bind", name: "", source: directory, destination: "/config", rw: false, anonymous: false)
            ])
        try await runtime.create(resolver, network: network)
        _ = try await runtime.start(resolverName)
        let before = try await runtime.container(resolverName)["status"]["networks"].array[0]["ipv4Address"].string
        let address = try #require(before.split(separator: "/").first.map(String.init))
        let resolvPath = directory + "/resolv.conf"
        try writeResolverFile(resolvPath, contents: resolverContents(address, config: [:]))
        var client = ContainerRecord(
            id: newID(), name: clientName, runtimeName: clientName, created: nowString(),
            config: [
                "Image": "alpine:3.22", "Entrypoint": ["sleep"], "Cmd": ["300"],
                "User": "65534:65534",
                "HostConfig": ["Memory": 268_435_456, "NanoCpus": 1_000_000_000, "ReadonlyRootfs": true],
            ],
            platform: "linux/arm64", mounts: [])
        client.serviceDNSPath = resolvPath
        try await runtime.create(client, network: network)
        _ = try await runtime.start(clientName)
        let docker = ProcessRunner(binary: "/usr/local/bin/container")
        for attempt in 0..<2 {
            let shown = try await docker.run(["exec", clientName, "cat", "/etc/resolv.conf"], timeout: .seconds(10))
            FileHandle.standardError.write(shown.stdout + shown.stderr)
            let response = try await docker.run(["exec", clientName, "nslookup", "probe"], timeout: .seconds(15))
            FileHandle.standardError.write(response.stdout + response.stderr)
            #expect(response.code == 0)
            #expect(String(decoding: response.stdout, as: UTF8.self).contains("10.20.30.40"))
            if attempt == 0 {
                try await runtime.stop(resolverName, seconds: 1, signal: nil)
                _ = try await runtime.start(resolverName)
                let after = try await runtime.container(resolverName)["status"]["networks"].array[0]["ipv4Address"]
                    .string
                #expect(before != after)
                let next = try #require(after.split(separator: "/").first.map(String.init))
                try writeResolverFile(resolvPath, contents: resolverContents(next, config: [:]))
                FileHandle.standardError.write(Data("Resolver moved from \(before) to \(after)\n".utf8))
            }
        }
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}
