/// Moby's `publish`/`expose` grammar: PORT[/PROTO] or START-END[/PROTO], with
/// `tcp` as the default and protocols compared as exact strings. Ranges stay
/// bounds rather than per-port sets, and extra `/` or `-` segments are invalid.
struct ContainerPortFilter {
    struct Selector {
        let proto: String
        let ports: ClosedRange<Int64>
    }
    let publish: [Selector]
    let expose: [Selector]

    init(_ filters: [String: [String]]) throws {
        func parse(_ key: String, _ value: String) throws -> Selector {
            guard !value.contains(":") else { throw invalid("filter for '\(key)' should not contain ':': \(value)") }
            let parts = value.split(separator: "/", omittingEmptySubsequences: false)
            let numbers = parts[0].split(separator: "-", omittingEmptySubsequences: false)
            let bounds = numbers.compactMap { $0.utf8.allSatisfy { (48...57).contains($0) } ? UInt16($0) : nil }
            guard parts.count <= 2, numbers.count <= 2, bounds.count == numbers.count, bounds[0] <= bounds.last!
            else { throw invalid("invalid \(key) filter: \(value)") }
            let proto = parts.count == 2 && !parts[1].isEmpty ? String(parts[1]) : "tcp"
            return Selector(proto: proto, ports: Int64(bounds[0])...Int64(bounds.last!))
        }
        publish = try (filters["publish"] ?? []).map { try parse("publish", $0) }
        expose = try (filters["expose"] ?? []).map { try parse("expose", $0) }
    }

    /// Like Moby, one listed port satisfying either group selects the record.
    /// DockAir lists configured ports in every state; unpublished ports have
    /// no host port, so they never satisfy `publish`, including port zero.
    func matches(_ record: ContainerRecord) -> Bool {
        guard !publish.isEmpty || !expose.isEmpty else { return true }
        return dockerPorts(record).0.array.contains { port in
            let proto = port["Type"].string
            let published = port["PublicPort"].int
            return publish.contains { $0.proto == proto && published > 0 && $0.ports.contains(published) }
                || expose.contains { $0.proto == proto && $0.ports.contains(port["PrivatePort"].int) }
        }
    }
}
