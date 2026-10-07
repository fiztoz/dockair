import Foundation
import Testing

@testable import DockAirCore

private let cutoffNow = Date(timeIntervalSince1970: 946_684_800.75)
private let cutoffUTC = TimeZone(secondsFromGMT: 0)!

@Test(arguments: [
    ("0", Int64(0), Int32(0)), ("00", 0, 0), ("0.0", 0, 0),
    ("+0", 946_684_800, 0), ("-0", 946_684_800, 0),
    ("1h30m", 946_679_400, 0), ("1.5h", 946_679_400, 0),
    (".5s", 946_684_800, 0), ("1.s", 946_684_799, 0),
    ("-250ms", 946_684_801, 0), ("30m30m", 946_681_200, 0),
    ("946684800.123456789", 946_684_800, 123_456_789),
    ("253402300799.999999999", 253_402_300_799, 999_999_999),
    ("2000-02-29Z", 951_782_400, 0),
    ("9999-12-31T23:59:59.999999999Z", 253_402_300_799, 999_999_999),
    ("9223372036854775807ns", -8_276_687_237, 0),
    ("-9223372036854775808ns", 10_170_056_837, 0),
])
func pruneUntilKnownCutoffVectors(value: String, seconds: Int64, nanos: Int32) throws {
    #expect(
        try pruneUntil([value], now: cutoffNow, timeZone: cutoffUTC)
            == PruneTimestamp(seconds: seconds, nanoseconds: nanos))
}

@Test(arguments: ["1ns", "1us", "1µs", "1μs", "1ms"])
func pruneUntilRelativeCutoffDoesNotRoundPastASecondBoundary(value: String) throws {
    #expect(
        try pruneUntil([value], now: Date(timeIntervalSince1970: 946_684_800), timeZone: cutoffUTC)
            == PruneTimestamp(seconds: 946_684_799, nanoseconds: 0))
    #expect(
        try pruneUntil([".1ns"], now: cutoffNow, timeZone: cutoffUTC)
            == PruneTimestamp(seconds: 946_684_800, nanoseconds: 0))
}

@Test(arguments: [
    "2000-01-01T00:00:00Z", "2000-01-01Z", "2000-01-01T00Z", "2000-01-01T00:00Z",
    "2000-01-01T07:00:00+07:00", "1999-12-31T19:00:00-05:00",
])
func pruneUntilCalendarOffsetsAndPartialTimes(value: String) throws {
    #expect(
        try pruneUntil([value], now: cutoffNow, timeZone: TimeZone(secondsFromGMT: 3600)!)
            == PruneTimestamp(seconds: 946_684_800, nanoseconds: 0))
}

@Test func pruneUntilCalendarFractionsAndFixedLocalOffset() throws {
    #expect(
        try pruneUntil(["2000-01-01T00:00:00.000000001Z"], now: cutoffNow, timeZone: cutoffUTC)
            == PruneTimestamp(seconds: 946_684_800, nanoseconds: 1))
    #expect(
        try pruneUntil(["2000-01-01"], now: cutoffNow, timeZone: TimeZone(secondsFromGMT: 7 * 3600)!)
            == PruneTimestamp(seconds: 946_659_600, nanoseconds: 0))
    // Moby uses the reference time's fixed offset, not the target date's DST rules.
    let summer = Date(timeIntervalSince1970: 1_719_792_000)
    #expect(
        try pruneUntil(["2000-01-01T00:00:00"], now: summer, timeZone: TimeZone(identifier: "America/New_York")!)
            == PruneTimestamp(seconds: 946_699_200, nanoseconds: 0))
    #expect(
        pruneCreationTime("2000-01-01T00:00:00.000000001Z")
            == PruneTimestamp(seconds: 946_684_800, nanoseconds: 1))
    #expect(pruneCreationTime("2000-01-01T00:00:00") == nil)
    #expect(pruneCreationTime("not-a-date") == nil)
}

@Test(arguments: [
    "", " ", "1h ", "1h\n", "0\n", "2000-01-01Z\n", "NaN", "Inf", "1e3", "1d", "1w",
    "-1", ".5", "1.", "1.0000000001", "1.0000000001s", "1h-1m", "--1h", "+", ".s",
    "9223372036854775808ns", "-9223372036854775809ns", "9223372036854775807ns1ns",
    "253402300800", "9223372036854775807", "0001-01-01Z", "1969-12-31Z", "10000-01-01Z",
    "2000-02-30Z", "2001-02-29Z", "2000-13-01Z", "2000-00-01Z", "2000-01-00Z",
    "2000-01-01T24:00:00Z", "2000-01-01T00:60:00Z", "2000-01-01T00:00:60Z",
    "2000-01-01T00:00:00+24:00", "2000-01-01T00:00:00+01:60", "2000-01-01T00:00:00z",
    "2000-01-01T00:00:00.1234567890Z", "2000-01-01T00:00Zjunk", "1h\0",
    String(repeating: "9", count: 255) + "h",
])
func pruneUntilRejectsMalformedOrOutOfRangeInput(value: String) {
    #expect(throws: APIError.self) { try pruneUntil([value], now: cutoffNow, timeZone: cutoffUTC) }
}

@Test func pruneUntilRequiresOneActiveDistinctValue() throws {
    #expect(try pruneUntil(nil, now: cutoffNow) == nil)
    #expect(try pruneUntil(["1h", "1h"], now: cutoffNow) == pruneUntil(["1h"], now: cutoffNow))
    for values in [[], ["1h", "60m"], [String(repeating: "0", count: 257)]] {
        #expect(throws: APIError.self) { try pruneUntil(values, now: cutoffNow) }
    }
}
