import Foundation

/// Network-list dangling uses a single *spelling*, unlike image-list dangling.
func networkListDangling(_ values: [String]?) throws -> Bool? {
    let distinct = Set(values ?? [])
    guard let value = distinct.first else { return nil }
    guard distinct.count == 1 else { throw invalid("got more than one value for filter key \"dangling\"") }
    switch value {
    case "true", "1": return true
    case "false", "0": return false
    default: throw invalid("invalid value for network filter 'dangling' (expected true, 1, false or 0)")
    }
}

/// Classify only networks visible in this response. This is not deletion authorization:
/// the store, native networks and native containers are separate observations.
func usedNetworkListNames(customIDs: [String: String], snapshot: Snapshot, native: [JSON]) -> Set<String> {
    guard !customIDs.isEmpty else { return [] }
    let persisted = Set(snapshot.containers.values.flatMap(containerNetworkNames))
    var used = Set(customIDs.compactMap { name, id in persisted.contains(name) || persisted.contains(id) ? name : nil })
    for container in native {
        let labels = container["configuration"]["labels"]
        for endpoint in container["configuration"]["networks"].array + container["status"]["networks"].array {
            let name = endpoint["network"].string
            guard let id = customIDs[name] else { continue }
            if container["id"].string == serviceDNSName(id), labels["io.dockair.id"].string == id,
                labels["io.dockair.service-dns"].string == id
            {
                continue
            }
            used.insert(name)
        }
    }
    return used
}
