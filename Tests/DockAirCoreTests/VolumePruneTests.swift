import Foundation
import Testing

@testable import DockAirCore

private struct VolumePruneFixture: Sendable {
    let store: Store
    let runtime: FixtureRuntime
    let gateway: Gateway

    func volume(_ name: String, labels: JSON = [:], options: JSON = [:]) async throws {
        let response = await gateway.handle(
            try Request(
                method: "POST", uri: "/volumes/create",
                body: JSON.object(["Name": .string(name), "Labels": labels, "DriverOpts": options]).data()))
        try #require(response.status == 201)
    }

    /// Returns the anonymous volume's generated name.
    func container(_ name: String, binds: [String] = [], anonymous: Bool = false) async throws -> (String, String?) {
        let config: JSON = [
            "Image": "alpine:3.22", "Volumes": anonymous ? ["/anonymous": [:]] : [:],
            "HostConfig": ["Memory": 268_435_456, "Binds": .strings(binds)],
        ]
        let response = await gateway.handle(
            try Request(method: "POST", uri: "/containers/create?name=" + name, body: config.data()))
        try #require(response.status == 201)
        let id = try JSON.decode(response.body)["Id"].string
        return (id, try store.container(id).mounts.first(where: { $0.anonymous })?.name)
    }

    func remove(_ id: String) async throws {
        let response = await gateway.handle(try Request(method: "DELETE", uri: "/containers/" + id))
        try #require(response.status == 204)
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
            try Request(method: "POST", uri: prefix + "/volumes/prune" + query + extra, body: body))
    }

    var names: Set<String> { Set(store.snapshot().volumes.keys) }
}

private func withVolumePruneFixture(_ body: (VolumePruneFixture) async throws -> Void) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    await gateway.reconcile()
    do {
        try await body(VolumePruneFixture(store: store, runtime: runtime, gateway: gateway))
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

private func volumesDeleted(_ response: Response) throws -> (names: [String], reclaimed: Int64) {
    try #require(response.status == 200)
    let json = try JSON.decode(response.body)
    try #require(Set(json.object.keys) == Set(["VolumesDeleted", "SpaceReclaimed"]))
    guard case .integer(let reclaimed) = json["SpaceReclaimed"], reclaimed >= 0 else {
        Issue.record("SpaceReclaimed must be a nonnegative integer")
        return (json["VolumesDeleted"].strings, 0)
    }
    return (json["VolumesDeleted"].strings, reclaimed)
}

extension Gateway {
    fileprivate func volumePruneEvents() -> (String, AsyncStream<JSON>) {
        let id = newID()
        let (stream, continuation) = AsyncStream<JSON>.makeStream(bufferingPolicy: .bufferingOldest(32))
        subscribers[id] = EventSubscriber(include: { _ in true }, continuation: continuation)
        return (id, stream)
    }

    fileprivate func finishVolumePruneEvents(_ id: String) {
        subscribers.removeValue(forKey: id)?.continuation.finish()
    }
}

@Test func anonymousContainerVolumesCarryMobyLabel() async throws {
    try await withVolumePruneFixture { f in
        let (_, anonymous) = try await f.container("labelled", anonymous: true)
        let name = try #require(anonymous)
        let labels = f.store.snapshot().volumes[name]?["Labels"]
        #expect(labels == [anonymousVolumeLabel: ""])
        let inspect = await f.gateway.handle(try Request(method: "GET", uri: "/volumes/" + name))
        #expect(try JSON.decode(inspect.body)["Labels"] == [anonymousVolumeLabel: ""])
        // An unnamed API volume is anonymous too; explicit labels are kept.
        let created = await f.gateway.handle(
            try Request(
                method: "POST", uri: "/volumes/create", body: JSON.object(["Labels": ["team": "blue"]]).data()))
        #expect(try JSON.decode(created.body)["Labels"] == ["team": "blue", anonymousVolumeLabel: ""])
        try await f.volume("named")
        #expect(f.store.snapshot().volumes["named"]?["Labels"] == [:])
    }
}

@Test(arguments: ["", "/v1.42", "/v1.45"])
func volumePruneDefaultsToUnusedAnonymousVolumes(prefix: String) async throws {
    try await withVolumePruneFixture { f in
        try await f.volume("named-unused")
        try await f.volume("named-ext4", options: ["type": "ext4", "size": "64M"])
        let (orphanOwner, orphan) = try await f.container("orphaned", anonymous: true)
        let (_, attached) = try await f.container("attached", binds: ["named-used:/data"], anonymous: true)
        try await f.remove(orphanOwner)
        let orphaned = try #require(orphan)
        let retained = try #require(attached)
        // Simulate an unlabelled anonymous volume from an earlier gateway.
        let (legacyOwner, legacyName) = try await f.container("legacy", anonymous: true)
        let legacy = try #require(legacyName)
        try f.store.update { $0.volumes[legacy]?["Labels"] = [:] }
        try await f.remove(legacyOwner)
        let mountpoint = try #require(f.store.snapshot().volumes[orphaned]?["Mountpoint"].string)

        let (subscription, stream) = await f.gateway.volumePruneEvents()
        let result = try volumesDeleted(try await f.prune(prefix: prefix))
        await f.gateway.finishVolumePruneEvents(subscription)
        #expect(result.names == [orphaned])
        // A freshly formatted ext4 image holds its journal and metadata blocks.
        #expect(result.reclaimed > 0)
        #expect(!FileManager.default.fileExists(atPath: mountpoint))
        #expect(f.names == ["named-unused", "named-ext4", "named-used", retained, legacy])
        var events: [JSON] = []
        for await event in stream { events.append(event) }
        #expect(
            events.map { [$0["Type"].string, $0["Action"].string, $0["Actor"]["ID"].string] } == [
                ["volume", "destroy", orphaned], ["volume", "prune", ""],
            ])
        #expect(events.first?["Actor"]["Attributes"] == ["driver": "local"])
        #expect(events.last?["Actor"]["Attributes"] == ["reclaimed": .string(String(result.reclaimed))])
        let noop = try volumesDeleted(try await f.prune(prefix: prefix))
        #expect(noop.names.isEmpty && noop.reclaimed == 0)
        let last = await f.gateway.eventHistory.events.last
        #expect(last?["Action"] == "prune" && last?["Actor"] == ["ID": "", "Attributes": ["reclaimed": "0"]])
    }
}

@Test(arguments: [
    (JSON.object(["all": ["true"]]), ""),
    (JSON.object(["all": ["1"]]), "/v1.45"),
    (JSON.object(["all": ["true": true]]), ""),
    (JSON.object([:]), "/v1.41"),
    (JSON.object(["all": ["true"]]), "/v1.41"),
])
func volumePruneAllIncludesUnusedNamedVolumes(filters: JSON, prefix: String) async throws {
    try await withVolumePruneFixture { f in
        try await f.volume("b-named")
        try await f.volume("a-named", options: ["type": "ext4"])
        let (_, used) = try await f.container("user", binds: ["c-used:/data"], anonymous: true)
        let result = try volumesDeleted(try await f.prune(filters, prefix: prefix))
        #expect(result.names == ["a-named", "b-named"])
        #expect(f.names == ["c-used", try #require(used)])
    }
}

@Test(arguments: [
    (JSON.object(["label": ["team=blue"]]), ["blue-api", "blue-web"]),
    (JSON.object(["label": ["team=blue", "tier=api"]]), ["blue-api"]),
    (JSON.object(["label": ["team"]]), ["blue-api", "blue-web", "red-api"]),
    (JSON.object(["label!": ["team=blue"]]), ["plain", "red-api"]),
    (JSON.object(["label!": ["team=blue", "tier=api"]]), ["blue-web", "plain", "red-api"]),
    (JSON.object(["label": ["tier=api"], "label!": ["team=red"]]), ["blue-api"]),
    (JSON.object(["label!": []]), []),
    (JSON.object(["label": ["team=blue": false]]), ["blue-api", "blue-web", "plain", "red-api"]),
])
func volumePruneLabelFiltersMatchContainerPrune(filters: JSON, expected: [String]) async throws {
    try await withVolumePruneFixture { f in
        try await f.volume("blue-api", labels: ["team": "blue", "tier": "api"])
        try await f.volume("blue-web", labels: ["team": "blue", "tier": "web"])
        try await f.volume("red-api", labels: ["team": "red", "tier": "api"])
        try await f.volume("plain")
        var all = filters
        all["all"] = ["true"]
        #expect(try volumesDeleted(try await f.prune(all)).names == expected)
    }
}

@Test(arguments: [
    (JSON.object(["until": ["1h"]]), 501),
    (JSON.object(["dangling": ["true"]]), 501),
    (JSON.object(["all": ["maybe"]]), 400),
    (JSON.object(["all": ["true", "false"]]), 400),
    (JSON.object(["label": [""]]), 400),
    (JSON.object(["label!": ["=value"]]), 400),
    (JSON.object(["all": "true"]), 400),
])
func volumePruneRejectsInvalidFiltersBeforeDeletion(filters: JSON, status: Int) async throws {
    try await withVolumePruneFixture { f in
        try await f.volume("kept")
        let (owner, _) = try await f.container("orphaned", anonymous: true)
        try await f.remove(owner)
        let before = f.names
        #expect(try await f.prune(filters).status == status)
        #expect(f.names == before)
    }
}

@Test func explicitVolumeLifecycleEventsUseTheActualDriver() async throws {
    try await withVolumePruneFixture { f in
        try await f.volume("observed", labels: ["driver": "not-the-driver", "team": "ci"])
        try await f.volume("observed")  // Idempotent create: no second event.
        #expect(f.store.snapshot().volumes["observed"]?["Labels"]["driver"] == "not-the-driver")
        let remove = try Request(method: "DELETE", uri: "/volumes/observed")
        #expect(await f.gateway.handle(remove).status == 204)
        #expect(await f.gateway.handle(remove).status == 404)
        let events = await f.gateway.eventHistory.events.filter { $0["Type"] == "volume" }
        #expect(events.map { $0["Action"].string } == ["create", "destroy"])
        #expect(events.allSatisfy { $0["Actor"]["ID"] == "observed" })
        #expect(events.first?["Actor"]["Attributes"] == ["driver": "local", "team": "ci"])
        #expect(events.last?["Actor"]["Attributes"] == ["driver": "local"])
    }
}

@Test func partialVolumePruneEmitsOnlyCompletedDestructions() async throws {
    try await withVolumePruneFixture { f in
        try await f.volume("a-removed")
        try await f.volume("b-retained")
        // An inconsistent fixture record makes the second removal return 404 after the first succeeds.
        try f.store.update { $0.volumes["b-retained"]?["Name"] = "z-missing" }
        let failure = try await f.prune(["all": ["true"]])
        #expect(failure.status == 404)
        #expect(f.names == ["b-retained"])
        let events = await f.gateway.eventHistory.events.filter { $0["Type"] == "volume" && $0["Action"] != "create" }
        #expect(events.map { $0["Action"].string } == ["destroy"])
        #expect(events.first?["Actor"] == ["ID": "a-removed", "Attributes": ["driver": "local"]])
    }
}

@Test func volumePruneRejectsConflictingLegacyAllAndExtraInputs() async throws {
    try await withVolumePruneFixture { f in
        try await f.volume("kept")
        // Moby appends `all=true` for 1.41, so any other spelling conflicts.
        #expect(try await f.prune(["all": ["false"]], prefix: "/v1.41").status == 400)
        #expect(try await f.prune(["all": ["True"]], prefix: "/v1.41").status == 400)
        #expect(try await f.prune(extra: "?force=1").status == 400)
        #expect(try await f.prune(body: Data("{}".utf8)).status == 400)
        #expect(f.names == ["kept"])
        let malformed = await f.gateway.handle(try Request(method: "POST", uri: "/volumes/prune?filters=%7B"))
        #expect(malformed.status == 400)
        #expect(f.names == ["kept"])
    }
}

@Test func volumePruneRetainsVolumesOfStoppedContainers() async throws {
    try await withVolumePruneFixture { f in
        // Created-but-never-started counts as a reference, like stopped containers.
        let (_, anonymous) = try await f.container("stopped", binds: ["shared:/data"], anonymous: true)
        let before = f.names
        #expect(before == ["shared", try #require(anonymous)])
        #expect(try volumesDeleted(try await f.prune(["all": ["true"]])).names.isEmpty)
        #expect(f.names == before)
    }
}
