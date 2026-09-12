import Darwin
import Foundation

/// An immutable view built from one native listing and one persisted snapshot.
/// Answers include only networks verified for the requesting container.
struct ServiceDiscovery: Sendable {
    struct Network: Sendable, Equatable {
        var addresses: [String: [String]] = [:]
        var clientNetworks: [String: [String]] = [:]
    }

    let networks: [String: Network]
    let reservedNames: Set<String>

    init(snapshot: Snapshot, containers: [JSON], nativeNetworks: [JSON]) {
        let liveNetworks = Dictionary(grouping: nativeNetworks, by: { $0["id"].string })
        let liveContainers = Dictionary(grouping: containers, by: { $0["id"].string })
        let ownedNetworks = snapshot.networks.filter { id, network in
            let live = liveNetworks[network["Name"].string] ?? []
            return network["ID"].string == id && live.count == 1
                && live[0]["configuration"]["labels"]["io.dockair.id"].string == id
        }
        let byName = Dictionary(grouping: ownedNetworks.values, by: { $0["Name"].string })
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
            for record in snapshot.containers.values {
                let configured = Set(containerNetworkNames(record).map { snapshot.networks[$0]?["Name"].string ?? $0 })
                guard configured.contains(name), configured.allSatisfy({ byName[$0]?.count == 1 }),
                    let candidates = liveContainers[record.runtimeName], candidates.count == 1
                else { continue }
                let native = candidates[0]
                guard native["configuration"]["labels"]["io.dockair.id"].string == record.id,
                    dockerContainerState(record, native) == "running"
                else { continue }
                let attachments = native["status"]["networks"].array
                guard attachments.count == configured.count,
                    Set(attachments.map { $0["network"].string }) == configured,
                    attachments.allSatisfy({ discoveryIPv4($0["ipv4Address"].string) != nil }),
                    let attachment = attachments.first(where: { $0["network"].string == name }),
                    let address = discoveryIPv4(attachment["ipv4Address"].string)
                else { continue }
                let membership = configured.compactMap { byName[$0]?.first?["ID"].string }.sorted()
                if let previous = clients[address], previous != membership { ambiguousClients.insert(address) }
                clients[address] = membership
                var names = Set([record.name, String(record.id.prefix(12))].compactMap(discoveryName))
                for (reference, endpoint) in record.config["NetworkingConfig"]["EndpointsConfig"].object
                where reference == id || reference == name {
                    names.formUnion(endpoint["Aliases"].strings.compactMap(discoveryName))
                }
                for alias in names { entries[alias, default: []].insert(address) }
            }
            result[id] = Network(
                addresses: entries.mapValues { $0.sorted() },
                clientNetworks: clients.filter { !ambiguousClients.contains($0.key) })
        }
        networks = result
        reservedNames = reserved
    }

    func records(networkID: String, clientAddress: String? = nil) -> [String: [String]] {
        guard let network = networks[networkID] else { return [:] }
        guard let clientAddress, let membership = network.clientNetworks[clientAddress], membership.count > 1 else {
            return network.addresses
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
