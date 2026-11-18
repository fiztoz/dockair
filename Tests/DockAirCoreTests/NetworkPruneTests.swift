import Foundation
import Testing

@testable import DockAirCore

private struct NetworkPruneFixture: Sendable {
    let store: Store
    let runtime: FixtureRuntime
    let gateway: Gateway

    @discardableResult
    func network(_ name: String, labels: JSON = [:]) async throws -> String {
        let response = await gateway.handle(
            try Request(
                method: "POST", uri: "/networks/create",
                body: JSON.object(["Name": .string(name), "Labels": labels]).data()))
        try #require(response.status == 201)
        return try JSON.decode(response.body)["Id"].string
    }

    func container(_ name: String, network: String) async throws {
        let config: JSON = [
            "Image": "alpine:3.22", "HostConfig": ["Memory": 268_435_456, "NetworkMode": .string(network)],
        ]
        let response = await gateway.handle(
            try Request(method: "POST", uri: "/containers/create?name=" + name, body: config.data()))
        try #require(response.status == 201)
    }

    /// A native container DockAir does not manage, such as one from Apple's CLI.
    func foreignAttachment(_ name: String, network: String) async {
        await runtime.replaceSnapshot(
            name,
            with: [
                "id": .string(name), "status": ["state": "running", "networks": [["network": .string(network)]]],
                "configuration": ["labels": [:]],
            ])
    }

    func prune(_ filters: JSON? = nil, prefix: String = "", extra: String = "", body: Data = Data()) async throws
        -> Response
    {
        var query = ""
        if let filters {
            let text = String(decoding: try filters.data(), as: UTF8.self)
            query = "?filters=" + (try #require(text.addingPercentEncoding(withAllowedCharacters: .alphanumerics)))
        }
        return await gateway.handle(
            try Request(method: "POST", uri: prefix + "/networks/prune" + query + extra, body: body))
    }

    var names: Set<String> { Set(store.snapshot().networks.values.map { $0["Name"].string }) }
    var nativeNames: Set<String> { get async { Set(await runtime.networkRecords.keys) } }
}

private func withNetworkPruneFixture(_ body: (NetworkPruneFixture) async throws -> Void) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    await gateway.reconcile()
    do {
        try await body(NetworkPruneFixture(store: store, runtime: runtime, gateway: gateway))
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

private func networksDeleted(_ response: Response) throws -> [String] {
    try #require(response.status == 200)
    let json = try JSON.decode(response.body)
    try #require(Set(json.object.keys) == Set(["NetworksDeleted"]))
    return json["NetworksDeleted"].strings
}

extension Gateway {
    fileprivate func networkPruneEvents() -> (String, AsyncStream<JSON>) {
        let id = newID()
        let (stream, continuation) = AsyncStream<JSON>.makeStream(bufferingPolicy: .bufferingOldest(32))
        subscribers[id] = EventSubscriber(include: { _ in true }, continuation: continuation)
        return (id, stream)
    }

    fileprivate func finishNetworkPruneEvents(_ id: String) {
        subscribers.removeValue(forKey: id)?.continuation.finish()
    }
}

@Test(arguments: ["", "/v1.41", "/v1.45"])
func networkPruneRemovesOnlyUnusedCustomNetworks(prefix: String) async throws {
    try await withNetworkPruneFixture { f in
        let unusedID = try await f.network("b-unused", labels: ["team": "blue"])
        try await f.network("a-unused")
        try await f.network("stopped-user")
        try await f.network("foreign-user")
        try await f.container("stopped", network: "stopped-user")
        await f.foreignAttachment("apple-cli", network: "foreign-user")

        let (subscription, stream) = await f.gateway.networkPruneEvents()
        #expect(try networksDeleted(try await f.prune(prefix: prefix)) == ["a-unused", "b-unused"])
        await f.gateway.finishNetworkPruneEvents(subscription)
        var events: [JSON] = []
        for await event in stream { events.append(event) }
        #expect(events.map { $0["Action"].string } == ["destroy", "destroy", "prune"])
        #expect(events.last?["Actor"] == ["ID": "", "Attributes": ["reclaimed": "0"]])
        #expect(events[1]["Actor"]["ID"].string == unusedID)
        #expect(events[0]["Actor"]["Attributes"] == ["name": "a-unused", "type": "bridge"])
        #expect(events[1]["Actor"]["Attributes"] == ["name": "b-unused", "type": "bridge", "team": "blue"])
        #expect(f.names == ["stopped-user", "foreign-user"])
        #expect(await f.nativeNames == ["stopped-user", "foreign-user"])
        #expect(try networksDeleted(try await f.prune(prefix: prefix)).isEmpty)
    }
}

@Test(arguments: [
    (JSON.object(["label": ["team=blue"]]), ["blue-api", "blue-web"]),
    (JSON.object(["label": ["team=blue", "tier=api"]]), ["blue-api"]),
    (JSON.object(["label!": ["team=blue", "tier=api"]]), ["blue-web", "plain", "red-api"]),
    (JSON.object(["label": ["tier=api"], "label!": ["team=red"]]), ["blue-api"]),
    (JSON.object(["label!": []]), []),
])
func networkPruneLabelFiltersMatchContainerPrune(filters: JSON, expected: [String]) async throws {
    try await withNetworkPruneFixture { f in
        try await f.network("blue-api", labels: ["team": "blue", "tier": "api"])
        try await f.network("blue-web", labels: ["team": "blue", "tier": "web"])
        try await f.network("red-api", labels: ["team": "red", "tier": "api"])
        try await f.network("plain")
        #expect(try networksDeleted(try await f.prune(filters)) == expected)
    }
}

@Test func networkPruneUntilUsesInclusiveCreationTime() async throws {
    try await withNetworkPruneFixture { f in
        let old = try await f.network("old")
        let boundary = try await f.network("boundary")
        let recent = try await f.network("recent")
        let unknown = try await f.network("unknown")
        try f.store.update {
            $0.networks[old]?["Created"] = "2000-01-01T00:00:00Z"
            $0.networks[boundary]?["Created"] = "2001-01-01T00:00:00Z"
            $0.networks[recent]?["Created"] = "9999-12-31T23:59:59Z"
            $0.networks[unknown]?["Created"] = "not a date"
        }
        #expect(try networksDeleted(try await f.prune(["until": ["2001-01-01T00:00:00Z"]])) == ["boundary", "old"])
        #expect(f.names == ["recent", "unknown"])
    }
}

@Test(arguments: [
    (JSON.object(["dangling": ["true"]]), 501),
    (JSON.object(["all": ["true"]]), 501),
    (JSON.object(["until": ["yesterday"]]), 400),
    (JSON.object(["until": ["1h", "2h"]]), 400),
    (JSON.object(["label": [""]]), 400),
    (JSON.object(["label": "x"]), 400),
])
func networkPruneRejectsInvalidFiltersBeforeDeletion(filters: JSON, status: Int) async throws {
    try await withNetworkPruneFixture { f in
        try await f.network("kept")
        #expect(try await f.prune(filters).status == status)
        #expect(try await f.prune(extra: "?force=1").status == 400)
        #expect(try await f.prune(body: Data("{}".utf8)).status == 400)
        #expect(f.names == ["kept"])
    }
}

@Test func networkRemovalLeavesReplacedNativeNetworkRunning() async throws {
    try await withNetworkPruneFixture { f in
        try await f.network("replaced")
        try await f.network("replaced-prune")
        for name in ["replaced", "replaced-prune"] {
            await f.runtime.replaceNetwork(
                name, with: ["id": .string(name), "configuration": ["labels": ["io.dockair.id": "external"]]])
        }
        let removed = await f.gateway.handle(try Request(method: "DELETE", uri: "/networks/replaced"))
        #expect(removed.status == 204)
        #expect(try networksDeleted(try await f.prune()) == ["replaced-prune"])
        #expect(f.names.isEmpty)
        #expect(await f.nativeNames == ["replaced", "replaced-prune"])
    }
}

@Test func networkRemovalRefusesForeignNativeAttachments() async throws {
    try await withNetworkPruneFixture { f in
        try await f.network("shared")
        await f.foreignAttachment("apple-cli", network: "shared")
        let removed = await f.gateway.handle(try Request(method: "DELETE", uri: "/networks/shared"))
        #expect(removed.status == 409)
        #expect(f.names == ["shared"])
        #expect(await f.nativeNames == ["shared"])
    }
}

@Test func networkPruneRemovesItsOwnServiceDNSHelper() async throws {
    try await withNetworkPruneFixture { f in
        let id = try await f.network("dns")
        let helper = serviceDNSName(id)
        try f.store.update { $0.networks[id]?["ServiceDNS"] = true }
        await f.runtime.replaceSnapshot(
            helper,
            with: [
                "id": .string(helper), "status": ["state": "running", "networks": [["network": "dns"]]],
                "configuration": ["labels": ["io.dockair.id": .string(id), "io.dockair.service-dns": .string(id)]],
            ])
        #expect(try networksDeleted(try await f.prune()) == ["dns"])
        #expect(await f.runtime.records[helper] == nil)
        #expect(await f.nativeNames.isEmpty)
    }
}

@Test func networkPruneFailureStopsAfterCommittedEarlierRemoval() async throws {
    try await withNetworkPruneFixture { f in
        for name in ["a", "b", "c"] { try await f.network(name) }
        await f.runtime.failDelete("b")
        let response = try await f.prune()
        #expect(response.status == 502)
        #expect(try JSON.decode(response.body)["message"].string.contains("after 1 completed removals"))
        #expect(f.names == ["b", "c"])
        #expect(await f.nativeNames == ["b", "c"])
        #expect(await f.gateway.eventHistory.events.filter { $0["Action"] == "prune" }.isEmpty)
    }
}
