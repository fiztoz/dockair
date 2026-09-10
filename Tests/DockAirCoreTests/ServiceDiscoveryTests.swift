import Foundation
import Testing

@testable import DockAirCore

@Test func serviceDiscoveryScopesSharedAliases() {
    let a = discoveryRecord("a", network: "blue", aliases: ["API", "api", "app.internal"])
    let b = discoveryRecord("b", network: "blue", aliases: ["api"])
    let c = discoveryRecord("c", network: "green", aliases: ["api"])
    let snapshot = discoverySnapshot([a, b, c])
    let index = ServiceDiscovery(
        snapshot: snapshot,
        containers: [
            discoveryNative(a, "10.0.0.2/24"), discoveryNative(b, "10.0.0.3/24"), discoveryNative(c, "10.1.0.2/24"),
        ],
        nativeNetworks: discoveryNetworks())
    #expect(index.addresses(for: "API.", networkID: "blue-id") == ["10.0.0.2", "10.0.0.3"])
    #expect(index.addresses(for: "api", networkID: "green-id") == ["10.1.0.2"])
    #expect(index.addresses(for: "app.internal", networkID: "green-id").isEmpty)
    #expect(index.addresses(for: a.name, networkID: "blue-id") == ["10.0.0.2"])
    #expect(index.addresses(for: "api", networkID: "unknown").isEmpty)
}

@Test func serviceDiscoveryRebuildDropsStaleAndUnownedRuns() {
    var record = discoveryRecord("a", network: "blue", aliases: ["api"])
    let original = discoveryNative(record, "10.0.0.2/24")
    func resolve(_ record: ContainerRecord, _ native: [JSON], _ networks: [JSON] = discoveryNetworks())
        -> ServiceDiscovery
    {
        ServiceDiscovery(snapshot: discoverySnapshot([record]), containers: native, nativeNetworks: networks)
    }
    #expect(resolve(record, [original]).addresses(for: "api", networkID: "blue-id") == ["10.0.0.2"])
    #expect(
        resolve(record, [discoveryNative(record, "10.0.0.9/24")]).addresses(for: "api", networkID: "blue-id") == [
            "10.0.0.9"
        ])
    #expect(resolve(record, []).addresses(for: "api", networkID: "blue-id").isEmpty)
    #expect(resolve(record, []).reservedNames.contains("api"))
    var replaced = original
    replaced["configuration"] = ["labels": ["io.dockair.id": "someone-else"]]
    #expect(resolve(record, [replaced]).networks["blue-id"]?.addresses.isEmpty == true)
    var stopped = original
    stopped["status"] = ["state": "stopped", "startedDate": "run-1"]
    #expect(resolve(record, [stopped]).networks["blue-id"]?.addresses.isEmpty == true)
    record.observedStart = "run-1"
    record.exitCode = 0
    #expect(resolve(record, [original]).networks["blue-id"]?.addresses.isEmpty == true)
    #expect(resolve(record, [original], []).networks.isEmpty)
}

@Test func serviceDiscoveryRejectsAmbiguousAndMismatchedMembership() {
    var record = discoveryRecord("a", network: "blue", aliases: ["api"])
    let native = discoveryNative(record, "10.0.0.2/24")
    func index(_ record: ContainerRecord, _ natives: [JSON], _ networks: [JSON] = discoveryNetworks())
        -> ServiceDiscovery
    {
        ServiceDiscovery(snapshot: discoverySnapshot([record]), containers: natives, nativeNetworks: networks)
    }
    #expect(index(record, [native, native]).addresses(for: "api", networkID: "blue-id").isEmpty)
    #expect(index(record, [native], discoveryNetworks() + discoveryNetworks()).networks.isEmpty)
    record.config["HostConfig"] = ["NetworkMode": "green"]
    #expect(index(record, [native]).addresses(for: "api", networkID: "blue-id").isEmpty)
    record.config["HostConfig"] = ["NetworkMode": "blue-id"]
    #expect(index(record, [native]).addresses(for: "api", networkID: "blue-id") == ["10.0.0.2"])
}

@Test func serviceDiscoveryValidatesNamesAndAddresses() {
    for invalid in [
        "", ".", "a..b", "a\nforward", "{", "a b", "a/b", "-api", "api-", "é", String(repeating: "a", count: 64),
    ] {
        #expect(discoveryName(invalid) == nil)
    }
    #expect(discoveryName("My_service.Example.") == "my_service.example")
    let record = discoveryRecord("a", network: "blue", aliases: ["api"])
    for invalid in ["bad/24", "10.0.0.2", "10.0.0.2/99", "127.0.0.1/8", "224.0.0.1/24", "0.0.0.0/24", "10.0.0.2/24/x"] {
        let index = ServiceDiscovery(
            snapshot: discoverySnapshot([record]), containers: [discoveryNative(record, invalid)],
            nativeNetworks: discoveryNetworks())
        #expect(index.addresses(for: "api", networkID: "blue-id").isEmpty)
    }
}

private func discoveryRecord(_ suffix: String, network: String, aliases: [String]) -> ContainerRecord {
    ContainerRecord(
        id: String(repeating: suffix, count: 64), name: "service-" + suffix, runtimeName: "service-" + suffix,
        created: "",
        config: [
            "HostConfig": ["NetworkMode": .string(network)],
            "NetworkingConfig": ["EndpointsConfig": .object([network: ["Aliases": .strings(aliases)]])],
        ], platform: "", mounts: [])
}

private func discoverySnapshot(_ records: [ContainerRecord]) -> Snapshot {
    var snapshot = Snapshot()
    snapshot.containers = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
    for name in ["blue", "green"] {
        snapshot.networks[name + "-id"] = ["ID": .string(name + "-id"), "Name": .string(name)]
    }
    return snapshot
}

private func discoveryNetworks() -> [JSON] {
    ["blue", "green"].map { name in
        ["id": .string(name), "configuration": ["labels": ["io.dockair.id": .string(name + "-id")]]]
    }
}

private func discoveryNative(_ record: ContainerRecord, _ address: String) -> JSON {
    [
        "id": .string(record.runtimeName), "configuration": ["labels": ["io.dockair.id": .string(record.id)]],
        "status": [
            "state": "running", "startedDate": "run-1",
            "networks": [["network": record.config["HostConfig"]["NetworkMode"], "ipv4Address": .string(address)]],
        ],
    ]
}
