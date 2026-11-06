import Foundation

/// A positive Moby list limit includes stopped containers and bounds the
/// matching results. Zero/negative/empty limits retain the ordinary all filter.
func containerListLimit(_ request: Request) throws -> Int? {
    guard let values = request.query["limit"] else { return nil }
    guard values.count == 1 else { throw invalid("limit accepts one value") }
    guard !values[0].isEmpty else { return nil }
    guard let limit = Int(values[0]) else { throw invalid("limit must be a signed integer") }
    return limit > 0 ? limit : nil
}

/// Exclusive before/since boundaries in the same order used by ordinary
/// listing, including its deterministic legacy timestamp tie-break. Apply this
/// window before other filters so an excluded or missing-native anchor works.
func containerListWindow(_ request: Request, filters: [String: [String]], snapshot: Snapshot) throws
    -> [ContainerRecord]
{
    let before = try containerListAnchor("before", request: request, filters: filters, snapshot: snapshot)
    let since = try containerListAnchor("since", request: request, filters: filters, snapshot: snapshot)
    let ordered = newestContainers(Array(snapshot.containers.values))
    let start = before.flatMap { id in ordered.firstIndex { $0.id == id }.map { $0 + 1 } } ?? 0
    let end = since.flatMap { id in ordered.firstIndex { $0.id == id } } ?? ordered.count
    guard start < end else { return [] }
    return Array(ordered[start..<end])
}

private func containerListAnchor(
    _ key: String, request: Request, filters: [String: [String]], snapshot: Snapshot
) throws -> String? {
    var selectors = filters[key] ?? []
    guard selectors.allSatisfy({ !$0.isEmpty }) else { throw invalid("\(key) needs a nonempty container reference") }
    if let values = request.query[key] {
        guard values.count == 1 else { throw invalid("\(key) accepts one query value") }
        // An empty legacy query is absent; an empty filter value is invalid.
        if !values[0].isEmpty { selectors.append(values[0]) }
    }
    var ids = Set<String>()
    for selector in Set(selectors).sorted() { ids.insert(try snapshot.container(selector).id) }
    guard ids.count <= 1 else {
        throw invalid("\(key) needs a single container; multiple different anchors are unsupported")
    }
    return ids.first
}

/// Parse once, then sort newest-first with exact fractional precision. Invalid
/// legacy timestamps follow known times; equal/unknown times use ascending IDs
/// because creation order discarded by old metadata cannot be recovered.
func newestContainers(_ records: [ContainerRecord]) -> [ContainerRecord] {
    records.map { (record: $0, created: pruneCreationTime($0.created)) }.sorted { lhs, rhs in
        switch (lhs.created, rhs.created) {
        case (.some(let left), .some(let right)):
            if left != right { return left > right }
        case (.some, .none): return true
        case (.none, .some): return false
        case (.none, .none): break
        }
        return lhs.record.id < rhs.record.id
    }.map(\.record)
}
