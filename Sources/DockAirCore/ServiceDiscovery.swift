import Darwin
import Foundation

/// An immutable view built from one native listing and one persisted snapshot.
/// Answers include only networks verified for the requesting container.
struct ServiceDiscovery: Sendable {
    struct Network: Sendable, Equatable {
        let internalOnly: Bool
        var addresses: [String: [String]] = [:]
        var clientNetworks: [String: [String]] = [:]
        var clientLinks: [String: [String: [String]]] = [:]
    }

    let networks: [String: Network]
    let reservedNames: Set<String>
    private let routedDefaultBridge: Bool

    init(snapshot: Snapshot, containers: [JSON], nativeNetworks: [JSON]) {
        let liveContainers = Dictionary(grouping: containers, by: { $0["id"].string })
        let ownedNetworks = ownedDiscoveryNetworks(snapshot, nativeNetworks)
        let byName = Dictionary(grouping: ownedNetworks.values, by: { $0["Name"].string })
        let defaultNetworks = nativeNetworks.filter { $0["id"].string == "default" }
        let hasDefault = defaultNetworks.count == 1
        routedDefaultBridge = hasDefault && !networkIsInternal(defaultNetworks[0], record: nil)
        var result: [String: Network] = [:]
        var reserved: Set<String> = []
        for record in snapshot.containers.values {
            if let name = discoveryName(record.name) { reserved.insert(name) }
            if let name = discoveryName(String(record.id.prefix(12))) { reserved.insert(name) }
            for endpoint in record.config["NetworkingConfig"]["EndpointsConfig"].object.values {
                reserved.formUnion(endpoint["Aliases"].strings.compactMap(discoveryName))
            }
        }
        for (id, network) in ownedNetworks {
            let name = network["Name"].string
            guard byName[name]?.count == 1 else { continue }
            var entries: [String: Set<String>] = [:]
            var clients: [String: [String]] = [:]
            var ambiguousClients: Set<String> = []
            var peers: [String: (ContainerRecord, String)] = [:]
            var subscribers: [(ContainerRecord, String)] = []
            for record in snapshot.containers.values {
                let configured = Set(containerNetworkNames(record).map { snapshot.networks[$0]?["Name"].string ?? $0 })
                guard configured.contains(name),
                    configured.allSatisfy({ $0 == "default" ? hasDefault : byName[$0]?.count == 1 }),
                    let address = discoveryAttachments(record, liveContainers[record.runtimeName], configured)?[name]
                else { continue }
                let membership = configured.compactMap {
                    $0 == "default" ? "dockair-default" : byName[$0]?.first?["ID"].string
                }
                .sorted()
                if clients[address] != nil { ambiguousClients.insert(address) }
                peers[record.name] = (record, address)
                if record.serviceLinks != nil { subscribers.append((record, address)) }
                clients[address] = membership
                var names = Set([record.name, String(record.id.prefix(12))].compactMap(discoveryName))
                for (reference, endpoint) in record.config["NetworkingConfig"]["EndpointsConfig"].object
                where reference == id || reference == name {
                    names.formUnion(endpoint["Aliases"].strings.compactMap(discoveryName))
                }
                for alias in names { entries[alias, default: []].insert(address) }
            }
            var clientLinks: [String: [String: [String]]] = [:]
            for (record, address) in subscribers where !ambiguousClients.contains(address) {
                guard let owner = linkComposeIdentity(record.config) else { continue }
                var answers: [String: Set<String>] = [:]
                for link in record.serviceLinks ?? [] {
                    guard let alias = discoveryName(link.alias), alias != serviceDNSReadyName else { continue }
                    // Reserve the alias in this client's view even while the linked peer is stopped.
                    if answers[alias] == nil { answers[alias] = [] }
                    guard let (peer, ip) = peers[link.container], !ambiguousClients.contains(ip),
                        let identity = linkComposeIdentity(peer.config), identity.project == owner.project,
                        identity.service == link.service,
                        peer.config["Labels"]["com.docker.compose.oneoff"].string.lowercased() != "true"
                    else { continue }
                    answers[alias, default: []].insert(ip)
                }
                clientLinks[address] = answers.mapValues { $0.sorted() }
            }
            result[id] = Network(
                internalOnly: network["Internal"].bool,
                addresses: entries.mapValues { $0.sorted() },
                clientNetworks: clients.filter { !ambiguousClients.contains($0.key) }, clientLinks: clientLinks)
        }
        networks = result
        reservedNames = reserved
    }

    func records(networkID: String, clientAddress: String? = nil) -> [String: [String]] {
        guard let network = networks[networkID] else { return [:] }
        guard let clientAddress, let membership = network.clientNetworks[clientAddress] else {
            return network.addresses
        }
        if membership.count == 1 {
            return network.addresses.merging(network.clientLinks[clientAddress] ?? [:]) { _, linked in linked }
        }
        var combined: [String: Set<String>] = [:]
        for id in membership {
            for (name, addresses) in networks[id]?.addresses ?? [:] {
                combined[name, default: []].formUnion(addresses)
            }
        }
        return combined.mapValues { $0.sorted() }
    }

    func addresses(for name: String, networkID: String, clientAddress: String? = nil) -> [String] {
        guard let name = discoveryName(name) else { return [] }
        return records(networkID: networkID, clientAddress: clientAddress)[name] ?? []
    }

    func forwardsExternalDNS(networkID: String, clientAddress: String? = nil) -> Bool {
        guard let network = networks[networkID] else { return false }
        if !network.internalOnly { return true }
        guard let clientAddress, let membership = network.clientNetworks[clientAddress] else { return false }
        return membership.contains {
            $0 == "dockair-default" ? routedDefaultBridge : networks[$0]?.internalOnly == false
        }
    }
}

func ownedDiscoveryNetworks(_ snapshot: Snapshot, _ networks: [JSON]) -> [String: JSON] {
    let live = Dictionary(grouping: networks, by: { $0["id"].string })
    return snapshot.networks.reduce(into: [:]) { owned, entry in
        let (id, record) = entry
        guard record["ID"].string == id, let candidates = live[record["Name"].string], candidates.count == 1,
            candidates[0]["configuration"]["labels"]["io.dockair.id"].string == id
        else { return }
        var effective = record
        effective["Internal"] = .bool(networkIsInternal(candidates[0], record: record))
        owned[id] = effective
    }
}

/// Check the native workload identity, lifecycle and complete set of interfaces before publishing an address.
func discoveryAttachments(_ record: ContainerRecord, _ candidates: [JSON]?, _ expected: Set<String>) -> [String:
    String]?
{
    guard let candidates, candidates.count == 1 else { return nil }
    let native = candidates[0]
    guard native["configuration"]["labels"]["io.dockair.id"].string == record.id,
        dockerContainerState(record, native) == "running"
    else { return nil }
    let interfaces = native["status"]["networks"].array
    guard interfaces.count == expected.count else { return nil }
    var addresses: [String: String] = [:]
    for interface in interfaces {
        let name = interface["network"].string
        guard expected.contains(name), addresses[name] == nil,
            let address = discoveryIPv4(interface["ipv4Address"].string)
        else { return nil }
        addresses[name] = address
    }
    return addresses
}

/// Accept Docker's underscore names, but reject whitespace and configuration syntax.
func discoveryName(_ name: String) -> String? {
    let name = name.hasSuffix(".") ? String(name.dropLast()) : name
    guard !name.isEmpty, name.utf8.count <= 253 else { return nil }
    let labels = name.split(separator: ".", omittingEmptySubsequences: false)
    for label in labels {
        let bytes = Array(label.utf8)
        guard (1...63).contains(bytes.count), bytes.first != 45, bytes.last != 45,
            bytes.allSatisfy({
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
            })
        else { return nil }
    }
    return name.lowercased()
}

func discoveryIPv4(_ value: String) -> String? {
    let parts = value.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, let prefix = Int(parts[1]), (0...32).contains(prefix) else { return nil }
    let address = String(parts[0])
    var parsed = in_addr()
    guard inet_pton(AF_INET, address, &parsed) == 1 else { return nil }
    let host = UInt32(bigEndian: parsed.s_addr)
    guard host != 0, host != UInt32.max, host >> 24 != 127, host >> 28 < 14 else { return nil }
    return address
}
