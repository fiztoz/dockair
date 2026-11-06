/// Match the same mount identities exposed by the container list. Docker uses
/// a nonempty volume Name in preference to Source; bind mounts use Source.
/// Destinations are also exact keys, not prefixes, regexes or host-path lookups.
func matchesContainerMounts(_ mounts: [ResolvedMount], _ selectors: [String]?) -> Bool {
    matches(selectors) { value in
        mounts.contains { mount in
            if !mount.destination.isEmpty, mount.destination == value { return true }
            let name = mount.type == "volume" ? mount.name : ""
            return (name.isEmpty ? mount.source : name) == value
        }
    }
}
