import Foundation

/// Parse selectors/cutoffs before native work; resolve every anchor from the same unfiltered catalog.
struct ImageListTimeOptions {
    private struct Selector {
        let original: String
        let value: String
        let id: Bool
    }
    private let before: [Selector]
    private let since: [Selector]
    private let until: PruneTimestamp?

    init(
        filters: [String: [String]], normalize: (String) throws -> String,
        now: Date = Date(), timeZone: TimeZone = .current
    ) throws {
        func selectors(_ values: [String]) throws -> [Selector] {
            try Set(values).sorted().map { value in
                try checkReference(value)
                if let prefix = imageIDPrefix(value) { return Selector(original: value, value: prefix, id: true) }
                return Selector(original: value, value: try normalize(value), id: false)
            }
        }
        before = try selectors(filters["before"] ?? [])
        since = try selectors(filters["since"] ?? [])
        // Unlike prune, list accepts multiple until values, ANDed as the earliest cutoff.
        var cutoff: PruneTimestamp?
        for value in Set(filters["until"] ?? []).sorted() {
            if let parsed = try pruneUntil([value], now: now, timeZone: timeZone) {
                cutoff = min(cutoff ?? parsed, parsed)
            }
        }
        until = cutoff
    }

    func resolve(_ groups: [String: [JSON]]) throws -> ImageListTimeWindow {
        func timestamp(_ selector: Selector) throws -> PruneTimestamp? {
            let matches: [String]
            if selector.id {
                matches = groups.keys.filter { $0.hasPrefix(selector.value) }
            } else {
                matches = groups.keys.filter { key in
                    (groups[key] ?? []).contains { imageStoreReference($0) == selector.value }
                }
            }
            guard matches.count <= 1 else { throw conflict("ambiguous image reference: \(selector.original)") }
            guard let id = matches.first, let group = groups[id] else { throw missingImage(selector.original) }
            let created = try imageListGroupCreationTime(group)
            // Moby uses Go's zero time as the absent-boundary sentinel, not Unix epoch zero.
            return created == imageListGoZeroTime ? nil : created
        }
        var upper = until
        for selector in before {
            if let created = try timestamp(selector) { upper = min(upper ?? created, created) }
        }
        var lower: PruneTimestamp?
        for selector in since {
            if let created = try timestamp(selector), created > imageListGoZeroTime {
                lower = max(lower ?? created, created)
            }
        }
        return ImageListTimeWindow(before: upper, since: lower)
    }
}

struct ImageListTimeWindow {
    let before: PruneTimestamp?
    let since: PruneTimestamp?

    func matches(_ group: [JSON]) throws -> Bool {
        guard before != nil || since != nil else { return true }
        // Missing creation metadata is not Unix epoch zero and cannot establish eligibility.
        guard let created = try imageListGroupCreationTime(group) else { return false }
        if let before, created >= before { return false }
        if let since, created <= since { return false }
        return true
    }
}

/// All references to one immutable descriptor must agree, independent of list/alias order.
func imageListGroupCreationTime(_ images: [JSON]) throws -> PruneTimestamp? {
    guard let first = images.first else { return nil }
    let created = try imageListCreationTime(first)
    for image in images.dropFirst() {
        guard try imageListCreationTime(image) == created else {
            throw APIError(502, "native aliases disagree on image creation time")
        }
    }
    return created
}

/// Apple selects the earliest variant's OCI creation date for its index-level image date.
/// Read original OCI strings when present, preserving precision lost by native Date encoding.
/// Legacy fixtures/adapters can supply creationDate directly. Native's epoch fallback is unknown
/// unless an original OCI created string establishes that it really is Unix epoch zero.
func imageListCreationTime(_ image: JSON) throws -> PruneTimestamp? {
    var dates: [PruneTimestamp] = []
    for variant in image["variants"].array {
        let value = variant["config"]["created"]
        if value == .null { continue }
        guard case .string(let text) = value, let date = imageCreationTimestamp(text) else {
            throw APIError(502, "invalid native OCI image creation time")
        }
        dates.append(date)
    }
    if let earliest = dates.min() { return earliest }
    let value = image["configuration"]["creationDate"]
    if value == .null { return nil }
    guard case .string(let text) = value, let date = imageCreationTimestamp(text) else {
        throw APIError(502, "invalid native image creation time")
    }
    return date == PruneTimestamp(seconds: 0, nanoseconds: 0) ? nil : date
}
