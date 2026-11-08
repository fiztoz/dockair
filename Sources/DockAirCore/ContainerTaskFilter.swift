/// Moby's `is-task` selects Swarm-managed task containers, which DockAir never
/// creates: `true` selects nothing and `false` does not restrict. Values are
/// exact `1`/`true` or `0`/`false`; as in Moby, an empty group or conflicting
/// values are invalid, and unlike Moby, unrecognized values are never ignored.
/// `isolation` needs no matcher: it is Windows-only, so Moby on Linux ignores it.
func containerTaskFilter(_ filters: [String: [String]]) throws -> Bool? {
    guard let values = filters["is-task"] else { return nil }
    guard !values.isEmpty else { throw invalid("invalid filter 'is-task'") }
    let selected = Set(
        values.map { value -> Bool? in
            switch value {
            case "1", "true": true
            case "0", "false": false
            default: nil
            }
        })
    guard selected.count == 1, let task = selected.first ?? nil else {
        throw invalid("invalid filter 'is-task=[\(Set(values).sorted().joined(separator: " "))]'")
    }
    return task
}
