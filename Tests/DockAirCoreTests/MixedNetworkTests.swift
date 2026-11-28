import Foundation
import Testing

@testable import DockAirCore

private let mixedBridge: JSON = ["Name": "bridge", "ID": "dockair-default"]
private let mixedBlue: JSON = ["Name": "blue", "ID": "blue-id"]
private let mixedRed: JSON = ["Name": "red", "ID": "red-id"]
private let mixedNetworks = ["blue-id": mixedBlue, "red-id": mixedRed]

private func mixedClient(_ mode: String = "bridge") -> ContainerRecord {
    ContainerRecord(
        id: newID(), name: "client", runtimeName: "native-client", created: "",
        config: ["Image": "alpine", "HostConfig": ["NetworkMode": .string(mode)]], platform: "", mounts: [])
}

@Test func mixedNetworkConnectKeepsPhysicalPrimaryAndSelectsManagedResolver() throws {
    var record = mixedClient()
    let initial = record.config
    let blue = try connectedContainerConfig(
        record, network: mixedBlue, endpoint: ["Aliases": ["blue-api"]], networks: mixedNetworks)
    #expect(record.config == initial)
    #expect(blue.primary == "default")
    record.config = blue.config
    #expect(containerNetworkOrder(record, primary: blue.primary) == ["default", "blue"])
    #expect(primaryServiceDNSNetwork(record, networks: mixedNetworks) == mixedBlue)
    record.serviceDNSPath = "/store/blue-id/resolv.conf"
    let endpoints = networkSettings(record, nil, networks: mixedNetworks)["Networks"]
    #expect(Set(endpoints.object.keys) == ["bridge", "blue"])
    #expect(endpoints["bridge"]["NetworkID"] == "dockair-default")
    #expect(endpoints["bridge"]["Aliases"].isEmpty)
    #expect(endpoints["blue"]["Aliases"] == ["blue-api"])
    let both = try connectedContainerConfig(record, network: mixedRed, endpoint: .null, networks: mixedNetworks)
    record.config = both.config
    #expect(containerNetworkOrder(record, primary: both.primary) == ["default", "blue", "red"])
    #expect(primaryServiceDNSNetwork(record, networks: mixedNetworks) == mixedBlue)

    var customFirst = mixedClient("red")
    let bridge = try connectedContainerConfig(
        customFirst, network: mixedBridge, endpoint: .null, networks: mixedNetworks)
    customFirst.config = bridge.config
    #expect(containerNetworkOrder(customFirst, primary: bridge.primary) == ["red", "default"])
    #expect(primaryServiceDNSNetwork(customFirst, networks: mixedNetworks) == mixedRed)

    var byID: JSON = [
        "HostConfig": ["NetworkMode": "dockair-default"],
        "NetworkingConfig": ["EndpointsConfig": ["dockair-default": ["NetworkID": "dockair-default"], "blue-id": [:]]],
    ]
    #expect(try resolveContainerNetwork(&byID, networks: mixedNetworks) == "default")
    #expect(Set(byID["NetworkingConfig"]["EndpointsConfig"].object.keys) == ["bridge", "blue"])
}

@Test func mixedNetworkConnectRejectsConflictingIdentityOptionsAndMounts() throws {
    let record = mixedClient()
    func connect(_ record: ContainerRecord, _ endpoint: JSON = [:], network: JSON = mixedBlue) throws {
        _ = try connectedContainerConfig(record, network: network, endpoint: endpoint, networks: mixedNetworks)
    }
    for invalid: JSON in [
        [], ["Aliases": ["invalid/name"]], ["Aliases": [3]], ["NetworkID": "red-id"],
        ["IPAMConfig": ["IPv4Address": "10.10.0.50"]], ["Links": ["other"]],
    ] {
        #expect(throws: APIError.self) { try connect(record, invalid) }
    }
    for invalid: JSON in [
        ["ID": "stale", "Name": "blue"], ["ID": "blue-id", "Name": "unmanaged"], ["ID": "dockair-default", "Name": ""],
    ] {
        #expect(throws: APIError.self) { try connect(record, network: invalid) }
    }
    #expect(throws: APIError.self) { try connect(record, network: mixedBridge) }
    #expect(throws: APIError.self) { try connect(mixedClient("none")) }
    #expect(throws: APIError.self) { try connect(mixedClient("red"), ["Aliases": ["alias"]], network: mixedBridge) }
    for host: JSON in [
        ["NetworkMode": "bridge", "Dns": ["192.0.2.5"]], ["NetworkMode": "bridge", "Tmpfs": ["/etc": ""]],
        ["NetworkMode": "bridge", "Tmpfs": ["/etc/resolv.conf": ""]],
    ] {
        var client = record
        client.config["HostConfig"] = host
        #expect(throws: APIError.self) { try connect(client) }
    }
    var mounted = record
    mounted.mounts = [
        ResolvedMount(
            type: "bind", name: "", source: "/fixture", destination: "/etc/conf/..", rw: true, anonymous: false)
    ]
    #expect(throws: APIError.self) { try connect(mounted) }
    var reserved = record
    reserved.name = "dockair-dns-ready.invalid"
    #expect(throws: APIError.self) { try connect(reserved) }
    var full = record
    var networks = mixedNetworks
    networks["third-id"] = ["Name": "third", "ID": "third-id"]
    networks["fourth-id"] = ["Name": "fourth", "ID": "fourth-id"]
    full.config["NetworkingConfig"] = ["EndpointsConfig": ["bridge": [:], "blue": [:], "red": [:], "third": [:]]]
    #expect(throws: APIError.self) {
        try connectedContainerConfig(full, network: networks["fourth-id"]!, endpoint: [:], networks: networks)
    }
}

@Test func mixedNetworkDiscoveryVerifiesBothPhysicalInterfacesAndScopesAliases() throws {
    var record = mixedClient()
    record.config = try connectedContainerConfig(
        record, network: mixedBlue, endpoint: ["Aliases": ["blue-api"]], networks: mixedNetworks
    ).config
    var snapshot = Snapshot()
    snapshot.networks = mixedNetworks
    snapshot.containers = [record.id: record]
    let ownedBlue: JSON = ["id": "blue", "configuration": ["labels": ["io.dockair.id": "blue-id"]]]
    let ownedRed: JSON = ["id": "red", "configuration": ["labels": ["io.dockair.id": "red-id"]]]
    let networks: [JSON] = [["id": "default"], ownedBlue, ownedRed]
    let bridge: JSON = ["network": "default", "ipv4Address": "192.168.64.7/24"]
    let blue: JSON = ["network": "blue", "ipv4Address": "10.1.0.9/24"]
    func discovery(_ interfaces: [JSON], _ nativeNetworks: [JSON]) -> ServiceDiscovery {
        let native: JSON = [
            "id": .string(record.runtimeName), "configuration": ["labels": ["io.dockair.id": .string(record.id)]],
            "status": ["state": "running", "networks": .array(interfaces)],
        ]
        return ServiceDiscovery(snapshot: snapshot, containers: [native], nativeNetworks: nativeNetworks)
    }
    let active = discovery([bridge, blue], networks)
    #expect(active.addresses(for: "blue-api", networkID: "blue-id") == ["10.1.0.9"])
    #expect(active.addresses(for: "client", networkID: "blue-id") == ["10.1.0.9"])
    #expect(active.addresses(for: "blue-api", networkID: "red-id").isEmpty)
    #expect(active.addresses(for: "blue-api", networkID: "dockair-default").isEmpty)
    #expect(discovery([blue], networks).addresses(for: "blue-api", networkID: "blue-id").isEmpty)
    #expect(discovery([bridge, blue], [ownedBlue, ownedRed]).addresses(for: "blue-api", networkID: "blue-id").isEmpty)
    #expect(
        discovery([bridge, blue], [["id": "default"], ["id": "blue"], ownedRed]).addresses(
            for: "blue-api", networkID: "blue-id"
        ).isEmpty)
}

@Test func mixedNetworkPreparationRequiresActiveDefaultBeforeCreatingManagedHelper() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.replaceNetwork("default", with: ["id": "default"])
    let store = try Store(directory: directory)
    let gateway = Gateway(store: store, runtime: runtime)
    let reserved = await gateway.handle(
        try Request(method: "POST", uri: "/networks/create", body: JSON.object(["Name": "dockair-default"]).data()))
    #expect(reserved.status == 409)
    let network = await gateway.handle(
        try Request(method: "POST", uri: "/networks/create", body: JSON.object(["Name": "blue"]).data()))
    #expect(network.status == 201)
    let id = try JSON.decode(network.body)["Id"].string
    let create = try Request(
        method: "POST", uri: "/containers/create?name=client",
        body: JSON.object([
            "Image": "alpine", "HostConfig": ["NetworkMode": "dockair-default"],
            "NetworkingConfig": [
                "EndpointsConfig": ["dockair-default": ["NetworkID": "dockair-default"], "blue": ["Aliases": ["api"]]]
            ],
        ]).data())
    #expect(await gateway.handle(create).status == 409)
    #expect(try await runtime.containers().isEmpty)
    await runtime.replaceSnapshot(
        "existing", with: ["id": "existing", "status": ["state": "running", "networks": [["network": "default"]]]])
    #expect(await gateway.handle(create).status == 201)
    let record = try store.container("client")
    #expect(record.serviceDNSPath == store.directory + "/dns/" + id + "/" + record.id + ".resolv")
    #expect(try await containerState(runtime.container(serviceDNSName(id))) == "running")
    let native = try await runtime.container(record.runtimeName)
    #expect(native["status"]["networks"].array.map { $0["network"].string } == ["default", "blue"])
    await gateway.closeStreams()
}
