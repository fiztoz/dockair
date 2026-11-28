import Foundation

/// Keep fractional timestamps exact when deciding whether destructive work is eligible.
struct PruneTimestamp: Comparable, Sendable {
    let seconds: Int64
    let nanoseconds: Int32

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.seconds < rhs.seconds || (lhs.seconds == rhs.seconds && lhs.nanoseconds < rhs.nanoseconds)
    }
}

/// Moby resolves durations once and truncates the resulting cutoff to Unix seconds.
/// Zone-less calendar inputs use the daemon's offset at the reference time, not
/// the historical DST offset at the requested date.
func pruneUntil(
    _ values: [String]?, now: Date = Date(), timeZone: TimeZone = .current
) throws -> PruneTimestamp? {
    guard let values else { return nil }
    let unique = Set(values)
    guard unique.count == 1, let value = unique.first, !value.isEmpty, value.utf8.count <= 256 else {
        throw invalid("until needs exactly one nonempty timestamp or duration")
    }
    if value != "0", let duration = goDurationNanoseconds(value) {
        let interval = now.timeIntervalSince1970
        guard interval.isFinite, (-62_104_060_800...253_402_300_799).contains(interval) else {
            throw invalid("until reference time is out of range")
        }
        let whole = Int64(floor(interval))
        let nanos = Int64((interval - Double(whole)) * 1_000_000_000)
        var seconds = whole - duration / 1_000_000_000
        let remainder = nanos - duration % 1_000_000_000
        if remainder < 0 { seconds -= 1 }
        if remainder >= 1_000_000_000 { seconds += 1 }
        guard (-62_104_060_800...253_402_300_799).contains(seconds) else {
            throw invalid("until cutoff is out of range")
        }
        return PruneTimestamp(seconds: seconds, nanoseconds: 0)
    }
    if let date = pruneCalendarTime(value, offset: timeZone.secondsFromGMT(for: now)) { return date }
    if let parts = pruneTimeMatch(#"^\+?([0-9]+)(?:\.([0-9]{1,9}))?$"#, value),
        let seconds = Int64(parts[1]), (0...253_402_300_799).contains(seconds)
    {
        return PruneTimestamp(seconds: seconds, nanoseconds: pruneNanoseconds(parts[2]))
    }
    throw invalid("invalid until timestamp or duration")
}

/// Stored creation times must have an explicit zone. Bad metadata is not old data.
func pruneCreationTime(_ value: String) -> PruneTimestamp? {
    guard value.utf8.count <= 64,
        value.hasSuffix("Z") || value.range(of: #"[+-][0-9]{2}:[0-9]{2}$"#, options: .regularExpression) != nil
    else { return nil }
    return pruneCalendarTime(value, offset: 0)
}

private func pruneCalendarTime(_ value: String, offset: Int) -> PruneTimestamp? {
    let pattern =
        #"^([0-9]{4})-([0-9]{2})-([0-9]{2})(?:T([0-9]{2})(?::([0-9]{2})(?::([0-9]{2})(?:\.([0-9]{1,9}))?)?)?)?(Z|[+-][0-9]{2}:[0-9]{2})?$"#
    guard let parts = pruneTimeMatch(pattern, value),
        let year = Int(parts[1]), (1970...9999).contains(year),
        let month = Int(parts[2]), (1...12).contains(month),
        let day = Int(parts[3]), (1...31).contains(day)
    else { return nil }
    let hour = Int(parts[4]) ?? 0
    let minute = Int(parts[5]) ?? 0
    let second = Int(parts[6]) ?? 0
    guard hour < 24, minute < 60, second < 60 else { return nil }
    var zone = offset
    if parts[8] == "Z" {
        zone = 0
    } else if !parts[8].isEmpty {
        let digits = parts[8].dropFirst().split(separator: ":")
        guard let hours = Int(digits[0]), hours < 24, let minutes = Int(digits[1]), minutes < 60 else { return nil }
        zone = (hours * 3600 + minutes * 60) * (parts[8].hasPrefix("-") ? -1 : 1)
    }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
    guard let date = calendar.date(from: components) else { return nil }
    let roundTrip = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
    guard roundTrip.year == year, roundTrip.month == month, roundTrip.day == day,
        roundTrip.hour == hour, roundTrip.minute == minute, roundTrip.second == second
    else { return nil }
    let seconds = Int64(date.timeIntervalSince1970) - Int64(zone)
    guard (-62_104_060_800...253_402_300_799).contains(seconds) else { return nil }
    return PruneTimestamp(seconds: seconds, nanoseconds: pruneNanoseconds(parts[7]))
}

/// Signed Go-style h/m/s/ms/us/µs/μs/ns components, bounded to Int64 nanoseconds.
/// Fractional components are limited to nine digits and truncated per component.
func goDurationNanoseconds(_ value: String) -> Int64? {
    var input = value[...]
    let negative = input.first == "-"
    if input.first == "+" || negative { input.removeFirst() }
    if input == "0" { return 0 }
    guard !input.isEmpty else { return nil }
    let units: [String: UInt64] = [
        "h": 3_600_000_000_000, "m": 60_000_000_000, "s": 1_000_000_000,
        "ms": 1_000_000, "us": 1000, "µs": 1000, "μs": 1000, "ns": 1,
    ]
    let limit = UInt64(Int64.max) + (negative ? 1 : 0)
    var total: UInt64 = 0
    while !input.isEmpty {
        guard
            let range = input.range(
                of: #"^(?:[0-9]+(?:\.[0-9]{0,9})?|\.[0-9]{1,9})(?:ns|us|µs|μs|ms|s|m|h)"#, options: .regularExpression)
        else { return nil }
        let component = String(input[range])
        let unit = String(component.drop(while: { $0.isASCII && ($0.isNumber || $0 == ".") }))
        let number = String(component.dropLast(unit.count))
        guard let multiplier = units[unit],
            let amount = Decimal(string: number, locale: Locale(identifier: "en_US_POSIX"))
        else { return nil }
        var scaled = amount * Decimal(multiplier)
        var integral = Decimal()
        NSDecimalRound(&integral, &scaled, 0, .down)
        guard !integral.isNaN, integral >= 0, integral <= Decimal(limit - total) else { return nil }
        total += NSDecimalNumber(decimal: integral).uint64Value
        input = input[range.upperBound...]
    }
    if negative && total == UInt64(Int64.max) + 1 { return Int64.min }
    return negative ? -Int64(total) : Int64(total)
}

private func pruneNanoseconds(_ digits: String) -> Int32 {
    digits.isEmpty ? 0 : Int32(digits + String(repeating: "0", count: 9 - digits.count))!
}

private func pruneTimeMatch(_ pattern: String, _ value: String) -> [String]? {
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
    let whole = NSRange(value.startIndex..., in: value)
    guard let match = regex.firstMatch(in: value, range: whole), match.range == whole else { return nil }
    return (0..<match.numberOfRanges).map { index in
        Range(match.range(at: index), in: value).map { String(value[$0]) } ?? ""
    }
}
