import Darwin
import Foundation
import Testing

@testable import DockAirCore

@Test func resolverFilePreservesInodeAndRejectsLinks() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let path = directory + "/resolv.conf"
    let first = try resolverContents("10.0.0.2", config: [:])
    let next = try resolverContents("192.168.100.200", config: [:])
    #expect(first.count == next.count)
    #expect(String(decoding: first, as: UTF8.self).hasPrefix("nameserver 10.0.0.2\n"))
    try writeResolverFile(path, contents: first)
    var before = stat()
    #expect(lstat(path, &before) == 0)
    let reader = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    defer { try? reader.close() }
    try writeResolverFile(path, contents: next)
    #expect(try reader.readToEnd() == next)
    var after = stat()
    #expect(lstat(path, &after) == 0)
    #expect(before.st_ino == after.st_ino && after.st_mode & 0o777 == 0o644)
    let symbolic = directory + "/symbolic"
    try FileManager.default.createSymbolicLink(atPath: symbolic, withDestinationPath: path)
    #expect(throws: (any Error).self) { try writeResolverFile(symbolic, contents: first) }
    #expect(link(path, directory + "/hard") == 0)
    #expect(throws: (any Error).self) { try writeResolverFile(path, contents: first) }
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == next)
}

@Test func serviceDNSNetworkValidation() throws {
    let id = newID()
    let networks: [String: JSON] = [id: ["ID": .string(id), "Name": "app"]]
    var config: JSON = [
        "Image": "alpine:3.22", "HostConfig": ["NetworkMode": .string(id)],
        "NetworkingConfig": [
            "EndpointsConfig": ["app": ["NetworkID": .string(id), "Aliases": ["web", "api.internal"]]]
        ],
    ]
    try validateCreate(config)
    #expect(try resolveContainerNetwork(&config, networks: networks) == "app")
    #expect(config["HostConfig"]["NetworkMode"].string == "app")
    for target in ["/", "/etc", "/etc/resolv.conf", "/etc/../etc/resolv.conf", "/etc/./", "//etc//resolv.conf"] {
        var shadowed = config
        var host = shadowed["HostConfig"]
        host["Tmpfs"] = .object([target: ""])
        shadowed["HostConfig"] = host
        #expect(throws: APIError.self, "mount target \(target) must not cover the managed resolver") {
            try resolveContainerNetwork(&shadowed, networks: networks)
        }
    }
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let mounts: JSON = [
        "HostConfig": ["Binds": .strings([directory + ":/etc/../etc/resolv.conf:ro"])],
        "Volumes": ["/etc/resolv.conf": [:]],
    ]
    let (resolved, created) = try store.resolveMounts(mounts)
    #expect(resolved.count == 1 && resolved.first?.destination == "/etc/resolv.conf")
    #expect(created.isEmpty)
    var mismatch = config
    mismatch["NetworkingConfig"] = ["EndpointsConfig": ["app": ["NetworkID": "another-network", "Aliases": ["web"]]]]
    #expect(throws: APIError.self) { try resolveContainerNetwork(&mismatch, networks: networks) }
    var builtin: JSON = ["NetworkingConfig": ["EndpointsConfig": ["bridge": ["Aliases": ["web"]]]]]
    #expect(throws: APIError.self) { try resolveContainerNetwork(&builtin, networks: networks) }
    for alias in ["a\nb", "*.example", "-bad", "dockair-dns-ready.invalid"] {
        var invalid = config
        invalid["NetworkingConfig"] = ["EndpointsConfig": ["app": ["Aliases": .strings([alias])]]]
        #expect(throws: APIError.self) { try validateCreate(invalid) }
    }
    #expect(throws: APIError.self) {
        try resolverContents("10.0.0.2", config: ["HostConfig": ["DnsOptions": ["a\nb"]]])
    }
    #expect(throws: APIError.self) { try resolverContents("10.0.0.2", config: ["HostConfig": ["DnsSearch": ["a b"]]]) }
}

@Test func serviceDNSRefusesToDeleteReplacedHelper() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory)
    let gateway = Gateway(store: store, runtime: runtime)
    let network: JSON = ["Name": "owned-network"]
    #expect(
        await gateway.handle(try Request(method: "POST", uri: "/networks/create", body: network.data())).status == 201)
    #expect(
        await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=owned-client",
                body: JSON.object(["Image": "alpine:3.22", "HostConfig": ["NetworkMode": "owned-network"]]).data())
        ).status == 201)
    let record = try #require(store.snapshot().networks.values.first)
    #expect(
        await gateway.handle(try Request(method: "DELETE", uri: "/containers/owned-client?force=true")).status == 204)
    let name = serviceDNSName(record["ID"].string)
    await runtime.replaceSnapshot(
        name, with: ["id": .string(name), "configuration": ["labels": ["io.dockair.id": "foreign"]]])
    #expect(await gateway.handle(try Request(method: "DELETE", uri: "/networks/owned-network")).status == 409)
    #expect(try await runtime.container(name)["configuration"]["labels"]["io.dockair.id"].string == "foreign")
}

@Test func serviceDNSMovesMixedGuestToRoutedHelperInExistingResolverFile() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory)
    let gateway = Gateway(store: store, runtime: runtime)
    var ids: [String: String] = [:]
    for (name, mode) in [("private", "hostOnly"), ("public", "nat")] {
        let request = try Request(
            method: "POST", uri: "/networks/create", body: JSON.object(["Name": .string(name)]).data())
        let response = await gateway.handle(request)
        try #require(response.status == 201)
        ids[name] = try JSON.decode(response.body)["Id"].string
        var network = try #require(await runtime.networks().first { $0["id"].string == name })
        network["configuration"]["mode"] = .string(mode)
        await runtime.replaceNetwork(name, with: network)
    }
    let config: JSON = [
        "Image": "alpine", "HostConfig": ["NetworkMode": "private"],
        "NetworkingConfig": ["EndpointsConfig": ["private": ["Aliases": ["client"]], "public": [:]]],
    ]
    let create = try Request(method: "POST", uri: "/containers/create?name=client", body: config.data())
    try #require(await gateway.handle(create).status == 201)
    let record = try store.container("client")
    let file = try #require(record.serviceDNSPath)
    let privateID = try #require(ids["private"])
    let publicID = try #require(ids["public"])
    #expect(file == store.directory + "/dns/" + privateID + "/" + record.id + ".resolv")
    func contents(for id: String) async throws -> Data {
        let info = try await runtime.container(serviceDNSName(id))
        let address = try #require(discoveryIPv4(info["status"]["networks"].array[0]["ipv4Address"].string))
        return try resolverContents(address, config: config)
    }
    let original = try await contents(for: privateID)
    let routed = try await contents(for: publicID)
    #expect(original != routed)
    #expect(try Data(contentsOf: URL(fileURLWithPath: file)) == routed)
    // Simulate the previous release's live, already-bound private helper file; refresh must update it in place.
    try writeResolverFile(file, contents: original)
    let reader = try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
    defer { try? reader.close() }
    await gateway.refreshServiceDNS()
    #expect(try reader.readToEnd() == routed)
    await gateway.closeStreams()
}

@Test func dnsAnswerAddressesReadsCompressedARecords() {
    // One question for "api", then a CNAME (skipped) and two A answers using name pointers.
    var reply: [UInt8] = [0x12, 0x34, 0x81, 0x80, 0, 1, 0, 3, 0, 0, 0, 0]
    reply += [3] + Array("api".utf8) + [0, 0, 1, 0, 1]
    reply += [0xc0, 0x0c, 0, 5, 0, 1, 0, 0, 0, 1, 0, 2, 0xc0, 0x0c]
    reply += [0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 1, 0, 4, 192, 168, 65, 3]
    reply += [0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 1, 0, 4, 10, 0, 0, 7]
    var first = in_addr()
    var second = in_addr()
    inet_pton(AF_INET, "192.168.65.3", &first)
    inet_pton(AF_INET, "10.0.0.7", &second)
    #expect(dnsAnswerAddresses(reply) == [first.s_addr, second.s_addr])
    // Truncated answers stop parsing instead of reading past the reply.
    #expect(dnsAnswerAddresses(Array(reply.dropLast(3))) == [first.s_addr])
    #expect(dnsAnswerAddresses([0, 1, 2]).isEmpty)
}
