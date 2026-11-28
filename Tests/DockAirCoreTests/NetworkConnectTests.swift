import Foundation
import Testing

@testable import DockAirCore

private struct NetworkConnectFixture {
    let runtime = FixtureRuntime()
    let store: Store
    let gateway: Gateway
    let record: ContainerRecord
    let targetID: String

    init(_ directory: String, primary: String = "blue") async throws {
        store = try Store(directory: directory)
        gateway = Gateway(store: store, runtime: runtime, anchorDefaultNetwork: primary == "bridge")
        await runtime.replaceNetwork("default", with: ["id": "default"])
        for name in ["blue", "green"] {
            let response = await gateway.handle(
                try Request(method: "POST", uri: "/networks/create", body: JSON.object(["Name": .string(name)]).data()))
            try #require(response.status == 201)
        }
        targetID = try #require(store.snapshot().networks.values.first { $0["Name"].string == "green" })["ID"].string
        let create = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=api",
                body: JSON.object([
                    "Image": "alpine", "HostConfig": ["NetworkMode": .string(primary)],
                ]).data()))
        try #require(create.status == 201)
        record = try store.container("api")
    }

    func connect(_ ref: String? = nil) async throws -> Response {
        await gateway.handle(
            try Request(
                method: "POST", uri: "/v1.45/networks/\(ref ?? targetID)/connect",
                body: JSON.object([
                    "Container": "api", "EndpointConfig": ["Aliases": ["private-api"]],
                ]).data()))
    }
}

@Test func networkConnectRetiresOriginalAndReconcilesInterruptedCleanup() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let fixture = try await NetworkConnectFixture(directory)
    await fixture.runtime.failDelete(fixture.record.runtimeName)
    let response = try await fixture.connect()
    #expect(response.status == 200)
    let current = try fixture.store.container("api")
    #expect(current.id == fixture.record.id)
    #expect(current.created == fixture.record.created)
    #expect(current.runtimeName != fixture.record.runtimeName)
    #expect(current.serviceDNSPath == fixture.record.serviceDNSPath)
    #expect(current.config["NetworkingConfig"]["EndpointsConfig"]["green"]["Aliases"] == ["private-api"])
    #expect(current.networkReplacementCleanup?.runtimeName == fixture.record.runtimeName)
    let freshGateway = Gateway(store: fixture.store, runtime: fixture.runtime)
    await fixture.runtime.allowDelete(fixture.record.runtimeName)
    await freshGateway.reconcile()
    #expect(try fixture.store.container("api").networkReplacementCleanup == nil)
    #expect(await fixture.runtime.records[fixture.record.runtimeName] == nil)
    #expect(await fixture.runtime.records[current.runtimeName] != nil)
    #expect(await fixture.runtime.forcedDeletes.isEmpty)
    #expect(try await fixture.connect().status == 409)
}

@Test func networkConnectFailedStageKeepsOriginalAndDropsCandidate() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let fixture = try await NetworkConnectFixture(directory)
    await fixture.runtime.failNetworkStage()
    #expect(try await fixture.connect().status == 502)
    let restored = try fixture.store.container("api")
    #expect(restored.runtimeName == fixture.record.runtimeName)
    #expect(restored.config == fixture.record.config)
    #expect(restored.networkReplacementCleanup == nil)
    #expect(await fixture.runtime.records.keys.allSatisfy { !$0.hasPrefix("dockair-net-") })
    #expect(await fixture.runtime.records[restored.runtimeName] != nil)
}

@Test(arguments: [false, true]) func networkConnectMovesOnlyTheInactiveResolverFile(failStage: Bool) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let fixture = try await NetworkConnectFixture(directory, primary: "bridge")
    try #require(try await fixture.connect().status == 200)
    let first = try fixture.store.container("api")
    let greenPath = try #require(first.serviceDNSPath)
    let originalDNS = try Data(contentsOf: URL(fileURLWithPath: greenPath))
    let blue = try #require(fixture.store.snapshot().networks.values.first { $0["Name"].string == "blue" })
    let bluePath = fixture.store.directory + "/dns/" + blue["ID"].string + "/" + first.id + ".resolv"
    if failStage { await fixture.runtime.failNetworkStage() }
    let response = try await fixture.connect("blue")
    let current = try fixture.store.container("api")
    #expect(response.status == (failStage ? 502 : 200))
    #expect(current.serviceDNSPath == (failStage ? greenPath : bluePath))
    #expect(FileManager.default.fileExists(atPath: greenPath) == failStage)
    #expect(FileManager.default.fileExists(atPath: bluePath) == !failStage)
    if failStage {
        #expect(try Data(contentsOf: URL(fileURLWithPath: greenPath)) == originalDNS)
        #expect(current.runtimeName == first.runtimeName)
    }
}

@Test(arguments: [false, true]) func networkConnectRecoversUncommittedCandidate(foreign: Bool) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let fixture = try await NetworkConnectFixture(directory)
    let name = "interrupted-candidate"
    var candidate = try await fixture.runtime.container(fixture.record.runtimeName)
    candidate["id"] = .string(name)
    if foreign { candidate["configuration"]["labels"]["io.dockair.id"] = .string(newID()) }
    await fixture.runtime.replaceSnapshot(name, with: candidate)
    let ownedFile =
        try await fixture.gateway.serviceDNSDirectory(fixture.targetID) + "/" + fixture.record.id + ".resolv"
    try Data("fixture".utf8).write(to: URL(fileURLWithPath: ownedFile))
    try fixture.store.update {
        $0.containers[fixture.record.id]?.networkReplacementCleanup = .init(
            runtimeName: name, resolverNetworkID: fixture.targetID)
    }
    let state = try JSONDecoder().decode(
        Snapshot.self, from: Data(contentsOf: URL(fileURLWithPath: directory + "/state.json")))
    #expect(state.containers[fixture.record.id]?.networkReplacementCleanup?.runtimeName == name)
    let freshGateway = Gateway(store: fixture.store, runtime: fixture.runtime)
    await freshGateway.reconcile()
    let restored = try fixture.store.container("api")
    #expect(restored.runtimeName == fixture.record.runtimeName)
    #expect(restored.networkReplacementCleanup == nil)
    #expect(!FileManager.default.fileExists(atPath: ownedFile))
    #expect(await fixture.runtime.records.keys.contains(name) == foreign)
    #expect(await fixture.runtime.records.keys.contains(restored.runtimeName))
}

@Test(arguments: [false, true]) func networkConnectRejectsPreviouslyStartedContainers(stopped: Bool) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let fixture = try await NetworkConnectFixture(directory)
    _ = try await fixture.runtime.start(fixture.record.runtimeName)
    if stopped { await fixture.runtime.stop(fixture.record.runtimeName, seconds: 0, signal: nil) }
    let response = try await fixture.connect()
    #expect(response.status == 501)
    #expect(try JSON.decode(response.body)["message"].string.contains("after first start"))
    #expect(try fixture.store.container("api").runtimeName == fixture.record.runtimeName)
}
