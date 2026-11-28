import Foundation

extension Gateway {
    func podNetworkObjects() async throws -> [JSON] {
        var networks = store.snapshot().enginePodNetworks
        for member in try await podMembers().values {
            for endpoint in member.row["endpoints"].array {
                // A created Engine member may report its configured network before its VM owns an address.
                guard !endpoint["address"].string.isEmpty else { continue }
                let id = endpoint["id"].string
                if let current = networks[id] {
                    guard current["Name"] == endpoint["name"],
                        current["Labels"]["com.docker.compose.network"] == endpoint["key"],
                        current["Labels"]["com.docker.compose.project"] == .string(member.project)
                    else { throw conflict("project network identity changed: " + id) }
                }
                if networks[id] == nil {
                    networks[id] = [
                        "Name": endpoint["name"], "Id": .string(id), "Created": .string(member.record.created),
                        "Driver": "bridge", "Scope": "local", "Internal": false, "EnableIPv4": true,
                        "EnableIPv6": false,
                        "Ingress": false, "Attachable": false, "Options": [:], "Containers": [:],
                        "IPAM": [
                            "Driver": "default", "Options": [:],
                            "Config": [],
                        ],
                        "Labels": [
                            "com.docker.compose.project": .string(member.project),
                            "com.docker.compose.network": endpoint["key"],
                        ],
                    ]
                }
                networks[id]?["IPAM"]["Config"] = [["Subnet": endpoint["subnet"], "Gateway": endpoint["gateway"]]]
                networks[id]?["Containers"][member.id] = [
                    "Name": .string(member.record.name), "EndpointID": endpoint["endpointID"],
                    "IPv4Address": .string("\(endpoint["address"].string)/\(endpoint["prefixLength"].int)"),
                    "IPv6Address": "",
                ]
            }
        }
        return networks.sorted(by: { $0.key < $1.key }).map(\.value)
    }

    func podNetwork(_ ref: String) async throws -> JSON? {
        let found = try await podNetworkObjects().filter { Self.matchesPodNetwork($0, reference: ref) }
        guard let first = found.first else { return nil }
        guard found.count == 1 else { throw conflict("ambiguous project network: " + ref) }
        do {
            _ = try storedNetwork(ref)
        } catch let error as APIError where error.status == 404 {
            return first
        }
        throw conflict("ambiguous network: " + ref)
    }

    func rejectPodNetworkAttachments(_ requested: Set<String>) async throws {
        let custom = requested.subtracting(["", "bridge", "default", "none", "host", "dockair-default"])
        guard !custom.isEmpty else { return }
        for network in try await podNetworkObjects()
        where custom.contains(where: { Self.matchesPodNetwork(network, reference: $0) }) {
            throw conflict("a stock container cannot join project network " + network["Name"].string)
        }
    }

    private static func matchesPodNetwork(_ network: JSON, reference: String) -> Bool {
        network["Name"].string == reference || (reference.count >= 4 && network["Id"].string.hasPrefix(reference))
    }
}
