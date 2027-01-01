import DockAirCore
import Foundation
import Testing

@testable import DockAirDesktop

private let full = String(repeating: "a", count: 64)
private let imageID = "sha256:" + full
private let network = ResourceRow(kind: .network, id: full, name: "lab", summary: "bridge")
private let volume = ResourceRow(kind: .volume, id: "cache", name: "cache", summary: "local")
private let image = ResourceRow(kind: .image, id: imageID, name: "web:v1", summary: "10MB")

private actor Script {
    private(set) var calls: [[String]] = []
    private var replies: [String]
    init(_ replies: [String] = []) { self.replies = replies }
    nonisolated var run: Fleet.Request { { try await self.reply($0) } }
    private func reply(_ args: [String]) throws -> Data {
        calls.append(args)
        guard !replies.isEmpty else { throw APIError(502, "Lost reply") }
        return Data(replies.removeFirst().utf8)
    }
}

private func disk(_ token: String) -> String {
    """
    [{"Name":"cache","CreatedAt":"2026-12-30T00:00:00Z","Driver":"local","Scope":"local",
    "Labels":{"io.dockair.desktop.volume":"\(token)"},"Mountpoint":"/private/data"}]
    """
}

@Test func desktopContainerInspectionHidesPrivateFieldsAndRejectsAnotherID() throws {
    let data = Data(
        """
        [{"Id":"\(full)","Name":"/web","Args":["secret"],"Config":{"Env":["secret"],"Labels":{"owner":"secret"}},
        "NetworkSettings":{"Networks":{"lab":{},"bridge":{}}},"Mounts":[{"Source":"secret","Destination":"/data"}]}]
        """.utf8)
    let facts = try ContainerFacts(data: data, expectedID: full)
    #expect(facts.fields == ["Name": "/web", "Networks": "bridge, lab", "Mount destinations": "/data"])
    #expect(throws: APIError.self) { try ContainerFacts(data: data, expectedID: String(repeating: "c", count: 64)) }
}

@MainActor @Test func desktopRestartAndRemoveNeverForceOrReplay() async throws {
    let live = #"{"ID":"\#(full)","Names":"web","State":"running"}"#
    let stopped = live.replacingOccurrences(of: "running", with: "exited")
    let script = Script([live, "", "", stopped])
    let fleet = Fleet(request: script.run)
    fleet.selected = full
    await fleet.refresh()
    let running = try #require(fleet.current)
    await fleet.change(running, action: .remove)
    await fleet.change(running, action: .restart)
    #expect(fleet.actionError != nil)
    #expect(await script.calls.map { $0.first ?? "" } == ["ps", "logs", "stats", "ps"])
    let removal = Script([stopped, "", stopped])
    let second = Fleet(request: removal.run)
    second.selected = full
    await second.refresh()
    let target = try #require(second.current)
    await second.change(target, action: .remove)
    #expect(await removal.calls.last == ["rm", full])
    #expect(await removal.calls.count == 4)
    #expect(second.actionError != nil)
    let restart = Script([live, "", "", live, "", ""])
    let third = Fleet(request: restart.run)
    third.selected = full
    await third.refresh()
    await third.change(running, action: .restart)
    #expect(await restart.calls[4] == ["restart", full])
    #expect(third.current == nil)
}

@Test func desktopVolumesRequireFreshMarkerAndMatchingSnapshot() async throws {
    let first = disk(UUID().uuidString)
    let known = try ResourceSnapshot(volume, data: Data(first.utf8))
    let unknown = try ResourceSnapshot(volume, data: Data(disk("").utf8))
    let script = Script([disk(UUID().uuidString), first, ""])
    let catalog = ResourceCatalog(request: script.run)
    #expect(!unknown.removable && known.removable)
    await #expect(throws: APIError.self) { try await catalog.remove(unknown) }
    await #expect(throws: APIError.self) { try await catalog.remove(known) }
    try await catalog.remove(known)
    #expect(
        await script.calls == [
            ["volume", "inspect", "cache"], ["volume", "inspect", "cache"], ["volume", "rm", "cache"],
        ])
}

@Test func desktopVolumeCreateRejectsConcurrentReuseWithoutCleanup() async throws {
    let script = Script(["", "cache", disk(UUID().uuidString)])
    let catalog = ResourceCatalog(request: script.run)
    await #expect(throws: APIError.self) { try await catalog.create(.volume, name: "cache") }
    let calls = await script.calls
    #expect(calls.map { $0[1] } == ["ls", "create", "inspect"])
    #expect(calls[1][2] == "--label")
    #expect(calls[1][3].hasPrefix("io.dockair.desktop.volume="))
}

@Test func desktopMalformedMetadataCannotAuthorizeResourceChanges() async throws {
    let valid = #"[{"Id":"\#(imageID)","RepoTags":["web:v1"],"RepoDigests":[]}]"#
    let snapshot = try ResourceSnapshot(image, data: Data(valid.utf8))
    for value in ["{}", "[null]", "null", "[123]"] {
        let malformed = valid.replacingOccurrences(of: "[]", with: value)
        let script = Script([malformed, ""])
        let catalog = ResourceCatalog(request: script.run)
        await #expect(throws: APIError.self) { try await catalog.remove(snapshot) }
        #expect(await script.calls == [["image", "inspect", imageID]])
    }
    let net = #"[{"Id":"\#(full)","Name":"lab","Driver":"bridge","Containers":{},"Labels":[]}]"#
    #expect(throws: APIError.self) { try ResourceSnapshot(network, data: Data(net.utf8)) }
}

@Test func desktopImageRemovalRevalidatesAllTagsAndGroupsAliases() async throws {
    let list = #"{"ID":"\#(imageID)","Repository":"web","Tag":"v1","Size":"10MB"}"#
    let one = #"[{"Id":"\#(imageID)","RepoTags":["web:v1"],"RepoDigests":[]}]"#
    let two = one.replacingOccurrences(of: "\"web:v1\"", with: "\"web:v1\",\"web:v2\"")
    let script = Script([list + "\n" + list.replacingOccurrences(of: "v1", with: "v2"), one, two, one, "", one, ""])
    let catalog = ResourceCatalog(request: script.run)
    let rows = try await catalog.list(.image)
    #expect(rows == [image])
    let snapshot = try await catalog.inspect(image)
    await #expect(throws: APIError.self) { try await catalog.remove(snapshot) }
    let renamed = one.replacingOccurrences(of: "web:v1", with: "web:v2")
    #expect(throws: APIError.self) { try ResourceSnapshot(image, data: Data(renamed.utf8)) }
    let multi = try ResourceSnapshot(image, data: Data(two.utf8))
    #expect(!multi.removable)
    try await catalog.tag(snapshot, as: "local/web:dev")
    try await catalog.remove(snapshot)
    #expect(await script.calls[4] == ["image", "tag", imageID, "local/web:dev"])
    #expect(await script.calls.last == ["image", "rm", imageID])
}

private let emptyEndpoints = #"[{"Id":"\#(full)","Name":"lab","Driver":"bridge","Containers":{}}]"#
private let unusedQuery = [
    "network", "ls", "--no-trunc", "--filter", "id=" + full, "--filter", "dangling=true", "--format", "{{.ID}}",
]

@Test func desktopNetworkWithNoLiveEndpointsCanStillBeInUse() async throws {
    // A created container reserves the network but does not appear in inspect's Containers map.
    let script = Script([emptyEndpoints, ""])
    let catalog = ResourceCatalog(request: script.run)
    let snapshot = try await catalog.inspect(network)
    #expect(snapshot.connectable && !snapshot.removable)
    #expect(snapshot.fields["Live endpoints"] == "0")
    #expect(snapshot.fields["Removal"]?.contains("created") == true)
    await #expect(throws: APIError.self) { try await catalog.remove(snapshot) }
    #expect(await script.calls == [["network", "inspect", full], unusedQuery])
}

@Test func desktopNetworkWithLiveEndpointsNeverOffersRemoval() async throws {
    let active = emptyEndpoints.replacingOccurrences(of: "{}", with: #"{"web":{}}"#)
    let script = Script([active])
    let snapshot = try await ResourceCatalog(request: script.run).inspect(network)
    #expect(!snapshot.removable && snapshot.connectable)
    #expect(snapshot.fields["Live endpoints"] == "1")
    #expect(await script.calls == [["network", "inspect", full]])
}

@Test func desktopNetworkRemovalRechecksUnusedIDAfterConfirmation() async throws {
    let inspect = ["network", "inspect", full]
    for reply in ["", String(repeating: "b", count: 64), full + "\n" + full, String(full.prefix(12))] {
        let script = Script([emptyEndpoints, full + "\n", emptyEndpoints, reply])
        let catalog = ResourceCatalog(request: script.run)
        let snapshot = try await catalog.inspect(network)
        try #require(snapshot.removable)
        await #expect(throws: APIError.self) { try await catalog.remove(snapshot) }
        #expect(await script.calls == [inspect, unusedQuery, inspect, unusedQuery])
    }
}

@Test func desktopNetworkRemovalRequiresPositiveUsageCheck() async throws {
    let inspect = ["network", "inspect", full]
    let failure = Script([emptyEndpoints])
    await #expect(throws: APIError.self) { try await ResourceCatalog(request: failure.run).inspect(network) }
    #expect(await failure.calls == [inspect, unusedQuery])

    let script = Script([emptyEndpoints, full, emptyEndpoints, full + "\n", ""])
    let catalog = ResourceCatalog(request: script.run)
    let snapshot = try await catalog.inspect(network)
    try await catalog.remove(snapshot)
    #expect(await script.calls == [inspect, unusedQuery, inspect, unusedQuery, ["network", "rm", full]])
}

@Test func desktopNetworkConnectRequiresCreatedMachineAndStableNetwork() async throws {
    let row = #"{"ID":"\#(full)","Names":"web","State":"created"}"#
    let target = try #require(try Machine.list(Data(row.utf8)).first)
    let ps = ["ps", "--all", "--no-trunc", "--format", "json"]
    let net = emptyEndpoints
    let changed = net.replacingOccurrences(of: full, with: String(repeating: "b", count: 64))
    let script = Script([
        net, full, row.replacingOccurrences(of: "created", with: "running"), row, changed, row, net, full, "",
    ])
    let catalog = ResourceCatalog(request: script.run)
    let snapshot = try await catalog.inspect(network)
    await #expect(throws: APIError.self) { try await catalog.connect(snapshot, to: target) }
    await #expect(throws: APIError.self) { try await catalog.connect(snapshot, to: target) }
    try await catalog.connect(snapshot, to: target)
    #expect(
        await script.calls == [
            ["network", "inspect", full], unusedQuery, ps, ps, ["network", "inspect", full], ps,
            ["network", "inspect", full], unusedQuery, ["network", "connect", full, full],
        ])
    let builtIn = ResourceRow(kind: .network, id: "dockair-default", name: "lab", summary: "bridge")
    let bridge = try ResourceSnapshot(builtIn, data: Data(net.replacingOccurrences(of: full, with: builtIn.id).utf8))
    #expect(!bridge.removable && !bridge.connectable)
}

@Test func desktopRejectsFlagsAndDuplicateCreatesBeforeMutation() async throws {
    let script = Script([#"{"Name":"cache","Driver":"local"}"#, "", "", ""])
    let catalog = ResourceCatalog(request: script.run)
    for kind in ResourceKind.allCases {
        await #expect(throws: APIError.self) { try await catalog.create(kind, name: "--help") }
    }
    await #expect(throws: APIError.self) { try await catalog.create(.volume, name: "cache") }
    try await catalog.create(.network, name: "lab")
    try await catalog.create(.image, name: "example.com:5050/web:v2")
    #expect(await script.calls.count == 4)
    #expect(await script.calls[2] == ["network", "create", "lab"])
    #expect(await script.calls.last == ["image", "pull", "--quiet", "example.com:5050/web:v2"])
}
