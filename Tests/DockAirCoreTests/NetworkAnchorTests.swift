import Foundation
import Testing

@testable import DockAirCore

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
        await f.gateway.reconcile()
        #expect(await f.anchorState == "running")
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
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try await f.runtime.create(defaultAnchorRecord(directory: directory), network: "default")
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
