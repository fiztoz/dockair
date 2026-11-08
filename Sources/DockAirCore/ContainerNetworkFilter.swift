/// Docker selects an exact network name or a NetworkID prefix. Apple clears
/// live attachments when a VM stops and cannot connect or disconnect networks,
/// so every state matches the persisted creation membership, under the names
/// and IDs list/inspect expose. Network `none` has no exposed ID.
func matchesContainerNetworks(_ record: ContainerRecord, networks: [String: JSON], _ selectors: [String]?) -> Bool {
    let identities = containerNetworkNames(record).map { name -> (name: String, id: String) in
        switch name {
        case "default": ("bridge", "dockair-default")
        case "none": ("none", "")
        default: (name, networks.values.first { $0["Name"].string == name }?["ID"].string ?? name)
        }
    }
    return matches(selectors) { value in
        identities.contains { $0.name == value || (!$0.id.isEmpty && $0.id.hasPrefix(value)) }
    }
}
