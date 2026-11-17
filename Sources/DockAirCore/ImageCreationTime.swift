import Foundation

/// Strict OCI/Go RFC3339 date-times, distinct from deliberately bounded user until syntax.
/// Integer Gregorian arithmetic preserves negative epochs and nanoseconds without a historical
/// calendar cutover. Arbitrarily long fractions are validated with constant working storage.
func imageCreationTimestamp(_ text: String) -> PruneTimestamp? {
    let bytes = text.utf8
    let zone = bytes.last == 90 ? [UInt8(90)] : Array(bytes.suffix(6))
    func number(_ digits: ArraySlice<UInt8>) -> Int? {
        var value = 0
        for digit in digits {
            guard (48...57).contains(digit) else { return nil }
            value = value * 10 + Int(digit - 48)
        }
        return value
    }
    var offset = 0
    if zone != [90] {
        guard zone.count == 6, zone[0] == 43 || zone[0] == 45, zone[3] == 58,
            let hours = number(zone[1...2]), hours < 24,
            let minutes = number(zone[4...5]), minutes < 60
        else { return nil }
        offset = (hours * 3600 + minutes * 60) * (zone[0] == 45 ? -1 : 1)
    }
    let body = bytes.dropLast(zone.count)
    let fixed = Array(body.prefix(19))
    guard fixed.count == 19, fixed[4] == 45, fixed[7] == 45, fixed[10] == 84,
        fixed[13] == 58, fixed[16] == 58,
        let year = number(fixed[0...3]), let month = number(fixed[5...6]), (1...12).contains(month),
        let day = number(fixed[8...9]), let hour = number(fixed[11...12]), hour < 24,
        let minute = number(fixed[14...15]), minute < 60, let second = number(fixed[17...18]), second < 60
    else { return nil }
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
    let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
    guard (1...lengths[month - 1]).contains(day) else { return nil }
    var tail = body.dropFirst(19).makeIterator()
    var nanoseconds: Int32 = 0
    var count = 0
    if let dot = tail.next() {
        guard dot == 46 else { return nil }
        var hasDigit = false
        while let digit = tail.next() {
            guard (48...57).contains(digit) else { return nil }
            hasDigit = true
            if count < 9 {
                nanoseconds = nanoseconds * 10 + Int32(digit - 48)
                count += 1
            }
        }
        guard hasDigit else { return nil }
    }
    while count < 9 {
        nanoseconds *= 10
        count += 1
    }
    // Gregorian civil-date decomposition into 400-year eras, with March as month zero.
    // Year 0000 is accepted by Go's decoder too; negative division must floor.
    let adjusted = year - (month <= 2 ? 1 : 0)
    let era = (adjusted >= 0 ? adjusted : adjusted - 399) / 400
    let yearOfEra = adjusted - era * 400
    let shiftedMonth = month + (month > 2 ? -3 : 9)
    let dayOfYear = (153 * shiftedMonth + 2) / 5 + day - 1
    let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
    let days = Int64(era * 146097 + dayOfEra - 719468)
    let seconds = days * 86400 + Int64(hour * 3600 + minute * 60 + second - offset)
    return PruneTimestamp(seconds: seconds, nanoseconds: nanoseconds)
}

let imageListGoZeroTime = PruneTimestamp(seconds: -62_135_596_800, nanoseconds: 0)
