import Foundation
import Testing

@testable import DockAirCore

@Test func defaultAnchorPolicyFollowsMacOSBridgeFixAndExplicitOverrides() {
    for (major, minor) in [(26, 7), (27, 2), (27, 3), (28, 0)] {
        let version = OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 1)
        let fixed = major == 28 || (major == 27 && minor == 3)
        #expect(NetworkBridgePolicy.cli(override: nil, version: version) == (fixed ? .native : .anchored))
        #expect(NetworkBridgePolicy.cli(override: "0", version: version) == (fixed ? .native : .unanchored))
        #expect(NetworkBridgePolicy.cli(override: "1", version: version) == .anchored)
    }
}

private struct NetworkAnchorFixture: Sendable {
    let directory: String
    let runtime: FixtureRuntime
    let gateway: Gateway

    /// A running native container DockAir does not manage, such as one from Apple's CLI.
    func foreignGuest(_ name: String, network: String) async {
        await runtime.replaceSnapshot(
            name,
            with: [
                "id": .string(name), "status": ["state": "running", "networks": [["network": .string(network)]]],
                "configuration": ["labels": [:]],
            ])
    }

    func status() async throws -> String {
        let response = await gateway.handle(try Request(method: "GET", uri: "/dockair/status"))
        return try JSON.decode(response.body)["defaultNetworkAnchor"].string
    }

    var anchorState: String? { get async { await runtime.records[defaultAnchorName]?["status"]["state"].string } }
}

private func withNetworkAnchorFixture(enabled: Bool = true, _ body: (NetworkAnchorFixture) async throws -> Void)
    async throws
{
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime, anchorDefaultNetwork: enabled)
    try await body(NetworkAnchorFixture(directory: directory, runtime: runtime, gateway: gateway))
}

@Test func defaultAnchorStartsOnIdleRuntimeAndStaysHidden() async throws {
    try await withNetworkAnchorFixture { f in
        await f.gateway.reconcile()
        let anchor = try #require(await f.runtime.records[defaultAnchorName])
        #expect(anchor["status"]["state"].string == "running")
        #expect(anchor["status"]["networks"].array.map { $0["network"].string } == ["default"])
        #expect(ownsDefaultAnchor(anchor))
        #expect(await f.runtime.lastRecord?.config["HostConfig"]["ReadonlyRootfs"].bool == true)
        #expect(FileManager.default.fileExists(atPath: f.directory + "/anchor/Corefile"))
        #expect(try await f.status() == "running")
        let listed = await f.gateway.handle(try Request(method: "GET", uri: "/containers/json?all=true"))
        #expect(try JSON.decode(listed.body).array.isEmpty)
        let network = await f.gateway.handle(try Request(method: "GET", uri: "/networks/bridge"))
        #expect(try JSON.decode(network.body)["Containers"].object.isEmpty)
        await f.gateway.reconcile()
        #expect(await f.runtime.createCount == 1)
        #expect(await f.runtime.startCount == 1)
    }
}

@Test func defaultAnchorDefersWhileOnlyOtherNetworksHaveGuests() async throws {
    try await withNetworkAnchorFixture { f in
        await f.foreignGuest("peer", network: "app")
        await f.gateway.reconcile()
        #expect(await f.anchorState == nil)
        #expect(await f.runtime.createCount == 0)
        let status = try await f.status()
        #expect(status.contains("deferred"))
    }
}

@Test func defaultAnchorJoinsBuiltInNetworkThatAlreadyHasGuest() async throws {
    try await withNetworkAnchorFixture { f in
        await f.foreignGuest("peer", network: "app")
        await f.foreignGuest("builder", network: "default")
        await f.gateway.reconcile()
        #expect(await f.anchorState == "running")
        let status = try await f.status()
        #expect(status == "running")
    }
}

@Test func defaultAnchorRestartsStoppedHelperWithoutRecreating() async throws {
    try await withNetworkAnchorFixture { f in
        await f.gateway.reconcile()
        await f.runtime.stop(defaultAnchorName, seconds: 0, signal: nil)
        try FileManager.default.removeItem(atPath: f.directory + "/anchor")
        await f.gateway.reconcile()
        #expect(await f.anchorState == "running")
        #expect(FileManager.default.fileExists(atPath: f.directory + "/anchor/Corefile"))
        #expect(await f.runtime.createCount == 1)
        #expect(await f.runtime.startCount == 2)
    }
}

@Test func defaultAnchorRefusesNameOwnedByAnotherResource() async throws {
    try await withNetworkAnchorFixture { f in
        await f.runtime.replaceSnapshot(
            defaultAnchorName,
            with: [
                "id": .string(defaultAnchorName), "status": ["state": "stopped", "networks": []],
                "configuration": ["labels": ["io.dockair.id": "foreign"]],
            ])
        await f.gateway.reconcile()
        #expect(await f.anchorState == "stopped")
        #expect(await f.runtime.startCount == 0)
        let status = try await f.status()
        #expect(status.contains("belongs to another resource"))
    }
}

@Test func defaultAnchorIsRemovedAfterOptOutButForeignNameIsKept() async throws {
    try await withNetworkAnchorFixture { f in await f.gateway.reconcile() }
    try await withNetworkAnchorFixture(enabled: false) { f in
        try privateDirectory(f.directory + "/anchor")
        try await f.runtime.create(defaultAnchorRecord(directory: f.directory + "/anchor"), network: "default")
        _ = try await f.runtime.start(defaultAnchorName)
        await f.gateway.reconcile()
        #expect(await f.runtime.records[defaultAnchorName] == nil)
        #expect(try await f.status() == "disabled")
    }
    try await withNetworkAnchorFixture(enabled: false) { f in
        await f.foreignGuest(defaultAnchorName, network: "default")
        await f.gateway.reconcile()
        #expect(await f.runtime.records[defaultAnchorName] != nil)
        #expect(await f.runtime.deleteAttempts.isEmpty)
    }
}

@Test func nativeBridgePolicyRetiresOwnedAnchorAndAllowsMixedStartWithOtherGuests() async throws {
    try await withNetworkAnchorFixture { f in
        await f.gateway.reconcile()
        try #require(await f.anchorState == "running")
        await f.gateway.closeStreams()
        await f.foreignGuest("peer", network: "custom")
        let gateway = Gateway(store: await f.gateway.store, runtime: f.runtime, bridgePolicy: .native)
        await gateway.reconcile()
        try await gateway.prepareMixedDefaultBridge()
        #expect(await f.anchorState == nil)
        #expect(await f.runtime.deleteAttempts == [defaultAnchorName])
        await gateway.closeStreams()
    }
}

@Test func defaultAnchorOptOutPreservesOtherStoresAnchor() async throws {
    try await withNetworkAnchorFixture(enabled: false) { f in
        try await f.runtime.create(defaultAnchorRecord(directory: f.directory + "/other/anchor"), network: "default")
        _ = try await f.runtime.start(defaultAnchorName)
        await f.gateway.reconcile()
        #expect(await f.anchorState == "running")
        #expect(await f.runtime.deleteAttempts.isEmpty)
    }
}

@Test(arguments: [false, true])
func defaultAnchorOptOutWaitsForAnotherGatewayAndSafeTopology(mixedBridgeFirst: Bool) async throws {
    try await withNetworkAnchorFixture { f in
        await f.gateway.reconcile()
        let borrower = Gateway(
            store: try Store(directory: f.directory + "/peer"), runtime: f.runtime, anchorDefaultNetwork: true)
        if mixedBridgeFirst {
            try await borrower.prepareMixedDefaultBridge()
        } else {
            await borrower.reconcile()
        }
        #expect(await f.runtime.createCount == 1)
        await f.gateway.closeStreams()
        let retiring = Gateway(store: await f.gateway.store, runtime: f.runtime, anchorDefaultNetwork: false)
        await retiring.reconcile()
        #expect(await f.anchorState == "running")
        #expect(await f.runtime.deleteAttempts.isEmpty)
        // An enabled gateway can exit while its managed workloads keep running.
        await f.foreignGuest("peer", network: "custom")
        await borrower.closeStreams()
        await retiring.reconcile()
        #expect(await f.anchorState == "running")
        try await f.runtime.delete("peer", force: true)
        await retiring.reconcile()
        #expect(await f.anchorState == nil)
        #expect(await f.runtime.deleteAttempts == ["peer", defaultAnchorName])
    }
}

@Test func defaultAnchorCannotBeAdoptedDuringOwnerRetirement() async throws {
    try await withNetworkAnchorFixture { f in
        await f.gateway.reconcile()
        await f.gateway.closeStreams()
        let borrower = Gateway(
            store: try Store(directory: f.directory + "/peer"), runtime: f.runtime, anchorDefaultNetwork: true)
        let retiring = Gateway(store: await f.gateway.store, runtime: f.runtime)
        await f.runtime.pauseDeletion(defaultAnchorName)
        let retirement = Task { await retiring.reconcile() }
        do {
            try await eventually { await f.runtime.deletionPending }
            await #expect(throws: APIError.self) { try await borrower.prepareMixedDefaultBridge() }
        } catch {
            await f.runtime.releaseDeletion()
            await retirement.value
            throw error
        }
        await f.runtime.releaseDeletion()
        await retirement.value
        #expect(await f.anchorState == nil)
        try await borrower.prepareMixedDefaultBridge()
        let newAnchor = try #require(await f.runtime.records[defaultAnchorName])
        #expect(await borrower.ownsLocalDefaultAnchor(newAnchor))
        #expect(await f.runtime.startCount == 2)
        await borrower.closeStreams()
    }
}

@Test func defaultAnchorRechecksNativeOwnershipAfterLocking() async throws {
    try await withNetworkAnchorFixture { f in
        await f.gateway.reconcile()
        let original = try #require(await f.runtime.records[defaultAnchorName])
        await f.gateway.closeStreams()
        await f.foreignGuest(defaultAnchorName, network: "default")
        let retiring = Gateway(store: await f.gateway.store, runtime: f.runtime)
        let borrower = Gateway(
            store: try Store(directory: f.directory + "/peer"), runtime: f.runtime, anchorDefaultNetwork: true)
        await retiring.refreshDefaultAnchor([defaultAnchorName: original])
        await borrower.refreshDefaultAnchor([defaultAnchorName: original])
        #expect(await f.runtime.deleteAttempts.isEmpty)
        #expect(await borrower.anchorLease == nil)
        #expect(await borrower.anchorError?.contains("ownership changed") == true)
    }
}

@Test func defaultAnchorBorrowerReleasesStoppedForeignHelperForItsOwner() async throws {
    try await withNetworkAnchorFixture { f in
        await f.gateway.reconcile()
        let borrower = Gateway(
            store: try Store(directory: f.directory + "/peer"), runtime: f.runtime, anchorDefaultNetwork: true)
        await borrower.reconcile()
        await f.gateway.closeStreams()
        await f.runtime.stop(defaultAnchorName, seconds: 0, signal: nil)
        await borrower.reconcile()
        #expect(await borrower.anchorLease == nil)
        #expect(await f.runtime.startCount == 1)
        let retiring = Gateway(store: await f.gateway.store, runtime: f.runtime)
        await retiring.reconcile()
        #expect(await f.anchorState == nil)
    }
}

@Test func defaultAnchorReplacesStoppedHelperLeftByRemovedStore() async throws {
    try await withNetworkAnchorFixture { f in
        // A verifier's gateway created the helper in a temporary store that has since been deleted.
        try await f.runtime.create(
            defaultAnchorRecord(directory: f.directory + "/removed-verifier/state/anchor"), network: "default")
        await f.gateway.reconcile()
        let anchor = try #require(await f.runtime.records[defaultAnchorName])
        #expect(anchor["status"]["state"].string == "running")
        #expect(await f.gateway.ownsLocalDefaultAnchor(anchor))
        #expect(await f.runtime.deleteAttempts == [defaultAnchorName])
        #expect(await f.runtime.forcedDeletes.isEmpty)
        #expect(await f.runtime.createCount == 2)
        #expect(try await f.status() == "running")
    }
}

@Test func defaultAnchorReplacesRunningHelperLeftByRemovedStoreOnlyWhenSafe() async throws {
    try await withNetworkAnchorFixture { f in
        try await f.runtime.create(
            defaultAnchorRecord(directory: f.directory + "/removed-verifier/state/anchor"), network: "default")
        _ = try await f.runtime.start(defaultAnchorName)
        await f.foreignGuest("peer", network: "app")
        await f.gateway.reconcile()
        let kept = try #require(await f.runtime.records[defaultAnchorName])
        #expect(kept["status"]["state"].string == "running")
        #expect(await f.gateway.ownsLocalDefaultAnchor(kept) == false)
        #expect(await f.runtime.deleteAttempts.isEmpty)
        #expect(try await f.status().contains("orphaned default network anchor"))
        try await f.runtime.delete("peer", force: true)
        try await f.gateway.prepareMixedDefaultBridge()
        let anchor = try #require(await f.runtime.records[defaultAnchorName])
        #expect(anchor["status"]["state"].string == "running")
        #expect(await f.gateway.ownsLocalDefaultAnchor(anchor))
        #expect(await f.runtime.forcedDeletes == ["peer", defaultAnchorName])
        await f.gateway.closeStreams()
    }
}

@Test func defaultAnchorKeepsStoppedHelperWhoseStoreStillExists() async throws {
    try await withNetworkAnchorFixture { f in
        // The owner's store is present but its anchor directory is not; only that owner may recreate it.
        try FileManager.default.createDirectory(atPath: f.directory + "/peer", withIntermediateDirectories: false)
        try await f.runtime.create(defaultAnchorRecord(directory: f.directory + "/peer/anchor"), network: "default")
        await f.gateway.reconcile()
        #expect(await f.anchorState == "stopped")
        #expect(await f.runtime.deleteAttempts.isEmpty)
        #expect(await f.runtime.startCount == 0)
        #expect(try await f.status().contains("belongs to a different DockAir store"))
    }
}

@Test func defaultAnchorDeferredBlocksWorkloadStartUntilPeerLeaves() async throws {
    try await withNetworkAnchorFixture { f in
        await f.foreignGuest("peer", network: "app")
        await f.gateway.reconcile()
        let config: JSON = ["Image": "alpine"]
        let created = await f.gateway.handle(
            try Request(method: "POST", uri: "/containers/create?name=app", body: try config.data()))
        #expect(created.status == 201)
        let start = try Request(method: "POST", uri: "/containers/app/start")
        let deferred = await f.gateway.handle(start)
        #expect(deferred.status == 409)
        #expect(await f.runtime.startCount == 0)
        try await f.runtime.delete("peer", force: true)
        #expect(await f.gateway.handle(start).status == 204)
        await f.gateway.closeStreams()
    }
}
