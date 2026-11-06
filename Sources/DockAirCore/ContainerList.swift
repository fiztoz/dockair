import Foundation

/// A positive Moby list limit includes stopped containers and bounds the
/// matching results. Zero/negative/empty limits retain the ordinary all filter.
func containerListLimit(_ request: Request) throws -> Int? {
    for key in ["before", "since"] {
        if request.query[key]?.contains(where: { !$0.isEmpty }) == true {
            throw unsupported("container list \(key) selection")
        }
    }
    guard let values = request.query["limit"] else { return nil }
    guard values.count == 1 else { throw invalid("limit accepts one value") }
    guard !values[0].isEmpty else { return nil }
    guard let limit = Int(values[0]) else { throw invalid("limit must be a signed integer") }
    return limit > 0 ? limit : nil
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
