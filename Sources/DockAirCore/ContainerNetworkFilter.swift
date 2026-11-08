/// Docker selects an exact network name or a NetworkID prefix. Apple clears
/// live attachments when a VM stops and cannot connect or disconnect networks,
/// so every state matches the persisted creation membership that list/inspect
/// project. Network `none` has no exposed ID.
func matchesContainerNetworks(_ record: ContainerRecord, networks: [String: JSON], _ selectors: [String]?) -> Bool {
    let identities = containerNetworkIdentities(record, networks: networks)
    return matches(selectors) { value in
        identities.contains { $0.name == value || (!$0.id.isEmpty && $0.id.hasPrefix(value)) }
    }
}
