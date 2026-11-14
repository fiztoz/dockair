import Foundation

/// A Unix instant as Moby builds it with `time.Unix(seconds, nanoseconds)`, with
/// the nanoseconds carried into 0..<1_000_000_000.
struct EventTimestamp: Comparable, Sendable {
    let seconds: Int64
    let nanoseconds: Int64

    init(seconds: Int64, nanoseconds: Int64) {
        var seconds = seconds
        var nanoseconds = nanoseconds
        if nanoseconds < 0 || nanoseconds >= 1_000_000_000 {
            let carry = nanoseconds / 1_000_000_000
            seconds &+= carry
            nanoseconds -= carry * 1_000_000_000
            if nanoseconds < 0 {
                nanoseconds += 1_000_000_000
                seconds &-= 1
            }
        }
        self.seconds = seconds
        self.nanoseconds = nanoseconds
    }

    init(_ date: Date) {
        let whole = date.timeIntervalSince1970.rounded(.down)
        self.init(seconds: Int64(whole), nanoseconds: Int64((date.timeIntervalSince1970 - whole) * 1e9))
    }

    /// Go's `Time.UnixNano`, which wraps for instants outside about 1678-2262.
    var unixNano: Int64 { seconds &* 1_000_000_000 &+ nanoseconds }

    static func < (lhs: EventTimestamp, rhs: EventTimestamp) -> Bool {
        (lhs.seconds, lhs.nanoseconds) < (rhs.seconds, rhs.nanoseconds)
    }

    /// The daemon's `eventTime`: seconds with an optional fraction, where an
    /// empty value or a seconds field of exactly -1 means "not set". Durations
    /// and RFC 3339 are converted by the Docker client, never by the daemon.
    static func parse(_ value: String) throws -> EventTimestamp? {
        guard !value.isEmpty else { return nil }
        let parts = value.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let seconds = try goParseInt(String(parts[0]))
        var nanoseconds: Int64 = 0
        if parts.count == 2 {
            let fraction = String(parts[1])
            nanoseconds = try goParseInt(fraction)
            // Moby scales by 10^(9 - digits); a longer fraction divides by 10^(digits - 9).
            let digits = fraction.utf8.count
            let scale = digits <= 9 ? pow(10, Double(9 - digits)) : 1 / pow(10, Double(digits - 9))
            nanoseconds = Int64(Double(nanoseconds) * scale)
        }
        return seconds == -1 ? nil : EventTimestamp(seconds: seconds, nanoseconds: nanoseconds)
    }
}

/// `strconv.ParseInt(value, 10, 64)` with Go's error text, which Moby returns verbatim.
private func goParseInt(_ value: String) throws -> Int64 {
    if let number = Int64(value) { return number }
    let digits =
        value.utf8.first.map { $0 == 43 || $0 == 45 } == true ? value.utf8.dropFirst() : value.utf8.dropFirst(0)
    let reason =
        !digits.isEmpty && digits.allSatisfy({ (48...57).contains($0) }) ? "value out of range" : "invalid syntax"
    var quoted = ""
    for character in value {
        switch character {
        case "\"": quoted += "\\\""
        case "\\": quoted += "\\\\"
        case "\n": quoted += "\\n"
        case "\r": quoted += "\\r"
        case "\t": quoted += "\\t"
        default: quoted.append(character)
        }
    }
    throw invalid("strconv.ParseInt: parsing \"\(quoted)\": \(reason)")
}

/// The `since`/`until` bounds of one `/events` request, validated as Moby's
/// `getEvents` does before it subscribes.
struct EventWindow: Sendable {
    let since: EventTimestamp?
    let until: EventTimestamp?

    init(since: String, until: String) throws {
        self.since = try EventTimestamp.parse(since)
        self.until = try EventTimestamp.parse(until)
        if let early = self.since, let late = self.until, late < early {
            throw invalid("`since` time (\(since)) cannot be after `until` time (\(until))")
        }
    }

    /// Only history, no live stream: `until` is strictly before the request time.
    func endsInPast(_ now: EventTimestamp) -> Bool { until.map { $0 < now } ?? false }

    /// How long a live stream stays open, or nil when it has no deadline.
    func remaining(_ now: EventTimestamp) -> Duration? {
        guard let until else { return nil }
        return .seconds(until.seconds &- now.seconds) + .nanoseconds(until.nanoseconds - now.nanoseconds)
    }
}
