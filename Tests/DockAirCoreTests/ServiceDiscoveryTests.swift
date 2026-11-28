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

@Test func serviceDiscoveryCombinesOnlyVerifiedClientNetworks() {
    let blue = discoveryRecord("a", network: "blue", aliases: ["front", "shared"])
    let green = discoveryRecord("b", network: "green", aliases: ["back", "shared"])
    var client = discoveryRecord("c", network: "blue", aliases: ["client-front"])
    client.config["NetworkingConfig"] = [
        "EndpointsConfig": ["blue": ["Aliases": ["client-front"]], "green": ["Aliases": ["client-back"]]]
    ]
    var dual = discoveryNative(client, "10.0.0.3/24")
    var status = dual["status"]
    status["networks"] = [
        ["network": "blue", "ipv4Address": "10.0.0.3/24"],
        ["network": "green", "ipv4Address": "10.1.0.3/24"],
    ]
    dual["status"] = status
    func index(_ nativeClient: JSON, networks: [JSON] = discoveryNetworks()) -> ServiceDiscovery {
        ServiceDiscovery(
            snapshot: discoverySnapshot([blue, green, client]),
            containers: [discoveryNative(blue, "10.0.0.2/24"), discoveryNative(green, "10.1.0.2/24"), nativeClient],
            nativeNetworks: networks)
    }
    let discovery = index(dual)
    #expect(discovery.addresses(for: "back", networkID: "blue-id", clientAddress: "10.0.0.3") == ["10.1.0.2"])
    #expect(discovery.addresses(for: "front", networkID: "green-id", clientAddress: "10.1.0.3") == ["10.0.0.2"])
    #expect(discovery.addresses(for: "back", networkID: "blue-id", clientAddress: "10.0.0.2").isEmpty)
    #expect(discovery.addresses(for: "back", networkID: "blue-id", clientAddress: "10.0.0.99").isEmpty)
    #expect(
        discovery.addresses(for: "shared", networkID: "blue-id", clientAddress: "10.0.0.3") == ["10.0.0.2", "10.1.0.2"])
    #expect(discovery.addresses(for: "client-back", networkID: "blue-id").isEmpty)
    let corefile = serviceDNSCorefile(discovery, networkID: "blue-id")
    #expect(corefile.contains("expr client_ip() in ['10.0.0.3']"))
    #expect(corefile.components(separatedBy: "10.1.0.2 back").count == 2)
    // A missing attachment or replaced network must not retain a broader DNS view.
    var partial = dual
    partial["status"] = discoveryNative(client, "10.0.0.3/24")["status"]
    #expect(index(partial).addresses(for: "back", networkID: "blue-id", clientAddress: "10.0.0.3").isEmpty)
    var replaced = discoveryNetworks()
    replaced[1]["configuration"] = ["labels": ["io.dockair.id": "foreign"]]
    #expect(
        index(dual, networks: replaced).addresses(for: "back", networkID: "blue-id", clientAddress: "10.0.0.3").isEmpty)
    // An ambiguous source IP must not select either container's combined view.
    var ambiguous = dual
    var duplicate = status
    duplicate["networks"] = [
        ["network": "blue", "ipv4Address": "10.0.0.2/24"],
        ["network": "green", "ipv4Address": "10.1.0.3/24"],
    ]
    ambiguous["status"] = duplicate
    #expect(index(ambiguous).addresses(for: "back", networkID: "blue-id", clientAddress: "10.0.0.2").isEmpty)
}

@Test func serviceDiscoveryInternalViewsLimitUpstreamToVerifiedRoutedClients() throws {
    let local = discoveryRecord("a", network: "blue", aliases: ["api"])
    let remote = discoveryRecord("b", network: "green", aliases: ["db"])
    var mixed = discoveryRecord("c", network: "blue", aliases: ["mixed"])
    mixed.config["NetworkingConfig"]["EndpointsConfig"]["green"] = [:]
    var mixedNative = discoveryNative(mixed, "10.0.0.3/24")
    mixedNative["status"]["networks"] = [
        ["network": "blue", "ipv4Address": "10.0.0.3/24"], ["network": "green", "ipv4Address": "10.1.0.3/24"],
    ]
    var snapshot = discoverySnapshot([local, remote, mixed])
    snapshot.networks["blue-id"]?["Internal"] = true
    let workloads = [discoveryNative(local, "10.0.0.2/24"), discoveryNative(remote, "10.1.0.2/24")]
    func config(_ native: [JSON], networks: [JSON] = discoveryNetworks(), id: String = "blue-id") -> String {
        let discovery = ServiceDiscovery(snapshot: snapshot, containers: workloads + native, nativeNetworks: networks)
        return serviceDNSCorefile(discovery, networkID: id)
    }
    func checkInternal(_ block: String) {
        #expect(block.contains("127.0.0.1 dockair-dns-ready.invalid"))
        #expect(block.contains("10.0.0.2 api"))
        // The final hosts handler answers unknown names with SERVFAIL, without querying any upstream.
        #expect(block.contains("    ttl 1\n    reload 0\n  }"))
        #expect(!block.contains("  forward . "))
    }
    let components = config([mixedNative]).components(separatedBy: "\n. {")
    try #require(components.count == 2)
    let routed = components[0]
    #expect(routed.contains("expr client_ip() in ['10.0.0.3']"))
    #expect(routed.contains("10.1.0.2 db") && routed.contains("10.0.0.2 api"))
    #expect(routed.contains("    reload 0\n    fallthrough\n  }") && routed.contains("  forward . /etc/resolv.conf"))
    checkInternal(components[1])
    #expect(components[1].contains("  template ANY ANY db {") && components[1].contains("    rcode NXDOMAIN"))
    #expect(!components[1].contains("10.1.0.2 db"))
    #expect(config([mixedNative], id: "green-id").components(separatedBy: "  forward . /etc/resolv.conf").count == 3)

    // A disappeared/foreign interface or ambiguous IP cannot keep a previously authorized routed view.
    checkInternal(config([discoveryNative(mixed, "10.0.0.3/24")]))
    var foreign = discoveryNetworks()
    foreign[1]["configuration"]["labels"]["io.dockair.id"] = "another-network"
    checkInternal(config([mixedNative], networks: foreign))
    var ambiguous = mixedNative
    ambiguous["status"]["networks"] = [
        ["network": "blue", "ipv4Address": "10.0.0.2/24"], ["network": "green", "ipv4Address": "10.1.0.3/24"],
    ]
    checkInternal(config([ambiguous]))
    snapshot.networks["green-id"]?["Internal"] = true
    let privateViews = config([mixedNative]).components(separatedBy: "\n. {")
    try #require(privateViews.count == 2)
    checkInternal(privateViews[0])
    #expect(privateViews[0].contains("10.1.0.2 db"))
    checkInternal(privateViews[1])

    // Docker's default bridge is routable and has no DockAir-owned DNS records of its own.
    mixed.config["NetworkingConfig"]["EndpointsConfig"] = ["blue": [:], "bridge": [:]]
    snapshot.containers[mixed.id] = mixed
    mixedNative["status"]["networks"] = [
        ["network": "blue", "ipv4Address": "10.0.0.3/24"], ["network": "default", "ipv4Address": "192.168.64.2/24"],
    ]
    let onDefault = config([mixedNative], networks: discoveryNetworks() + [["id": "default"]])
    #expect(onDefault.components(separatedBy: "  forward . /etc/resolv.conf").count == 2)
    let owned = ownedDiscoveryNetworks(snapshot, discoveryNetworks() + [["id": "default"]])
    let privatePrimary = try #require(owned["blue-id"])
    #expect(serviceDNSResolverNetwork(mixed, primary: privatePrimary, verified: owned)["ID"] == "blue-id")
    checkInternal(config([mixedNative]))
    let hostOnlyDefault: JSON = ["id": "default", "configuration": ["mode": "hostOnly"]]
    checkInternal(config([mixedNative], networks: discoveryNetworks() + [hostOnlyDefault]))
    snapshot.networks["blue-id"]?["Internal"] = false
    var live = discoveryNetworks()
    live[0]["configuration"]["mode"] = "hostOnly"
    checkInternal(config([mixedNative], networks: live + [hostOnlyDefault]))
    live[0]["configuration"]["mode"] = "nat"
    snapshot.networks["blue-id"]?["Internal"] = true
    #expect(config([], networks: live).contains("  forward . /etc/resolv.conf"))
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

@Test func hostDNSResolvesCurrentComposeReplicasOnTheirPrimaryInterfaces() {
    var web = discoveryRecord("a", network: "blue", aliases: ["other"])
    web.config["Labels"] = ["com.dockair.compose.service": "web.api", "com.dockair.compose.project": "orders"]
    web.config["NetworkingConfig"]["EndpointsConfig"]["green"] = ["Aliases": ["web"]]
    var replica = discoveryRecord("b", network: "blue", aliases: [])
    replica.config["Labels"] = ["com.docker.compose.service": "web.api", "com.docker.compose.project": "orders"]
    var other = discoveryRecord("c", network: "blue", aliases: [])
    other.config["Labels"] = ["com.docker.compose.service": "web.api", "com.docker.compose.project": "billing"]
    var oneOff = discoveryRecord("d", network: "blue", aliases: [])
    oneOff.config["Labels"] = replica.config["Labels"]
    oneOff.config["Labels"]["com.docker.compose.oneoff"] = "True"
    var native = discoveryNative(web, "10.0.0.2/24")
    native["status"]["networks"] = [
        ["network": "green", "ipv4Address": "10.1.0.2/24"], ["network": "blue", "ipv4Address": "10.0.0.2/24"],
    ]
    let snapshot = discoverySnapshot([web, replica, other, oneOff])
    let containers = [
        native, discoveryNative(replica, "10.0.0.3/24"), discoveryNative(other, "10.0.0.4/24"),
        discoveryNative(oneOff, "10.0.0.5/24"),
    ]
    func answer(_ service: String, _ project: String, live: [JSON]? = nil, networks: [JSON] = discoveryNetworks())
        -> [String]
    {
        hostServiceAddresses(
            service: service, project: project, snapshot: snapshot, containers: live ?? containers, networks: networks)
    }
    #expect(answer("web.api", "orders") == ["10.0.0.2", "10.0.0.3"])
    #expect(answer("web.api", "billing") == ["10.0.0.4"])
    #expect(answer(web.name, "") == ["10.0.0.2"])
    #expect(answer("other", "").isEmpty)
    #expect(answer("other", "orders").isEmpty)
    #expect(answer("web.api", "orders", live: [native, native]).isEmpty)
    #expect(answer("web.api", "orders", networks: []).isEmpty)
    var foreign = native
    foreign["configuration"]["labels"]["io.dockair.id"] = "foreign"
    #expect(answer(web.name, "", live: [foreign]).isEmpty)
    var stopped = native
    stopped["status"]["state"] = "stopped"
    #expect(answer(web.name, "", live: [stopped]).isEmpty)
}

@Test func hostDNSResolvesAnOwnedWorkloadOnTheStockDefaultBridge() {
    let record = discoveryRecord("e", network: "bridge", aliases: [])
    var native = discoveryNative(record, "192.168.64.2/24")
    native["status"]["networks"] = [["network": "default", "ipv4Address": "192.168.64.2/24"]]
    #expect(
        hostServiceAddresses(
            service: record.name, project: "", snapshot: discoverySnapshot([record]),
            containers: [native], networks: [["id": "default"]]) == ["192.168.64.2"])
}

@Test func composeServiceLinksPublishOnlyToTheirSubscriberAndFollowRecreation() {
    let project = "workflow"
    func labels(_ service: String) -> JSON {
        ["com.docker.compose.project": .string(project), "com.docker.compose.service": .string(service)]
    }
    var provider = discoveryRecord("a", network: "blue", aliases: ["postgres"])
    provider.config["Labels"] = labels("postgres")
    var subscriber = discoveryRecord("b", network: "blue", aliases: [])
    subscriber.config["Labels"] = labels("n8n")
    subscriber.serviceLinks = [.init(container: provider.name, service: "postgres", alias: "postgres-1")]
    let bystander = discoveryRecord("c", network: "blue", aliases: [])
    func index(_ peer: ContainerRecord?, address: String = "10.0.0.2/24", bystanderIP: String = "10.0.0.4/24")
        -> ServiceDiscovery
    {
        let peers = peer.map { [$0] } ?? []
        let records = [subscriber, bystander] + peers
        let live =
            [discoveryNative(subscriber, "10.0.0.3/24"), discoveryNative(bystander, bystanderIP)]
            + peers.map { discoveryNative($0, address) }
        return ServiceDiscovery(
            snapshot: discoverySnapshot(records), containers: live, nativeNetworks: discoveryNetworks())
    }
    let discovery = index(provider)
    #expect(discovery.addresses(for: "postgres-1", networkID: "blue-id", clientAddress: "10.0.0.3") == ["10.0.0.2"])
    for address: String? in ["10.0.0.4", "10.0.0.2", nil] {
        #expect(discovery.addresses(for: "postgres-1", networkID: "blue-id", clientAddress: address).isEmpty)
    }
    let blocks = serviceDNSCorefile(discovery, networkID: "blue-id").components(separatedBy: ". {\n")
    #expect(blocks.filter { $0.contains("10.0.0.2 postgres-1") }.count == 1)
    #expect(blocks.last?.contains("postgres-1") == false)
    #expect(index(nil).addresses(for: "postgres-1", networkID: "blue-id", clientAddress: "10.0.0.3").isEmpty)
    provider.id = String(repeating: "d", count: 64)
    #expect(
        index(provider, address: "10.0.0.9/24").addresses(
            for: "postgres-1", networkID: "blue-id", clientAddress: "10.0.0.3") == ["10.0.0.9"])
    #expect(
        index(provider, bystanderIP: "10.0.0.3/24").addresses(
            for: "postgres-1", networkID: "blue-id", clientAddress: "10.0.0.3"
        ).isEmpty)
    provider.config["Labels"] = labels("unrelated")
    #expect(index(provider).addresses(for: "postgres-1", networkID: "blue-id", clientAddress: "10.0.0.3").isEmpty)
}
