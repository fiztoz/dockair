import Darwin
import Foundation

/// An immutable view built from one native listing and one persisted snapshot.
/// The transport chooses a network; names never fall back to another network.
struct ServiceDiscovery: Sendable {
    struct Network: Sendable, Equatable {
        var addresses: [String: [String]] = [:]
    }

    let networks: [String: Network]
    let reservedNames: Set<String>

    init(snapshot: Snapshot, containers: [JSON], nativeNetworks: [JSON]) {
        let liveNetworks = Dictionary(grouping: nativeNetworks, by: { $0["id"].string })
        let liveContainers = Dictionary(grouping: containers, by: { $0["id"].string })
        var result: [String: Network] = [:]
        var reserved: Set<String> = []
        for record in snapshot.containers.values {
            if let name = discoveryName(record.name) { reserved.insert(name) }
            if let name = discoveryName(String(record.id.prefix(12))) { reserved.insert(name) }
            for endpoint in record.config["NetworkingConfig"]["EndpointsConfig"].object.values {
                reserved.formUnion(endpoint["Aliases"].strings.compactMap(discoveryName))
            }
        }
        for (id, network) in snapshot.networks {
            let name = network["Name"].string
            guard network["ID"].string == id, let live = liveNetworks[name], live.count == 1,
                live[0]["configuration"]["labels"]["io.dockair.id"].string == id
            else { continue }
            var entries: [String: Set<String>] = [:]
            for record in snapshot.containers.values {
                let configured = containerNetworkNames(record)
                guard !configured.isEmpty, configured.isSubset(of: [id, name]),
                    let candidates = liveContainers[record.runtimeName], candidates.count == 1
                else { continue }
                let native = candidates[0]
                guard native["configuration"]["labels"]["io.dockair.id"].string == record.id,
                    dockerContainerState(record, native) == "running"
                else { continue }
                let attachments = native["status"]["networks"].array
                guard attachments.count == 1, attachments[0]["network"].string == name,
                    let address = discoveryIPv4(attachments[0]["ipv4Address"].string)
                else { continue }
                var names = Set([record.name, String(record.id.prefix(12))].compactMap(discoveryName))
                for (reference, endpoint) in record.config["NetworkingConfig"]["EndpointsConfig"].object
                where reference == id || reference == name {
                    names.formUnion(endpoint["Aliases"].strings.compactMap(discoveryName))
                }
                for alias in names { entries[alias, default: []].insert(address) }
            }
            result[id] = Network(addresses: entries.mapValues { $0.sorted() })
        }
        networks = result
        reservedNames = reserved
    }

    func addresses(for name: String, networkID: String) -> [String] {
        guard let name = discoveryName(name) else { return [] }
        return networks[networkID]?.addresses[name] ?? []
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
