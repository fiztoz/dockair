/// Moby's in-memory event buffer (`eventsLimit` in daemon/events): the newest 256
/// events, oldest dropped first. It is never written to disk, so history ends
/// with the gateway process.
struct EventHistory: Sendable {
    static let capacity = 256
    private(set) var events: [JSON] = []

    mutating func record(_ event: JSON) {
        if events.count == Self.capacity { events.removeFirst() }
        events.append(event)
    }

    /// Moby's `loadBufferedEvents`: oldest first, nothing unless a bound is set,
    /// both bounds inclusive, and the scan stops at the first event older than
    /// `since`. Moby treats an `until` at or before the epoch as no upper bound.
    func replay(_ window: EventWindow, where include: (JSON) -> Bool) -> [JSON] {
        guard window.since != nil || window.until != nil else { return [] }
        let since = window.since?.unixNano ?? 0
        let until = window.until?.unixNano ?? 0
        var replayed: [JSON] = []
        for event in events.reversed() {
            let time = event["timeNano"].int
            if time < since { break }
            if until > 0 && time > until { continue }
            if include(event) { replayed.append(event) }
        }
        return replayed.reversed()
    }
}
