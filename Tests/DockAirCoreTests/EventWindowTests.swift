import Foundation
import Testing

@testable import DockAirCore

// Expected values follow moby v26.1.0 api/types/time/timestamp.go `ParseTimestamps`
// and api/server/router/system/system_routes.go `eventTime`/`getEvents`.

@Test(
    arguments: [
        ("1700000000", 1_700_000_000, 0),
        ("0", 0, 0),
        ("+5", 5, 0),
        ("-5", -5, 0),
        ("1700000000.5", 1_700_000_000, 500_000_000),
        ("1700000000.05", 1_700_000_000, 50_000_000),
        ("1700000000.000000001", 1_700_000_000, 1),
        ("1700000000.123456789", 1_700_000_000, 123_456_789),
        // A fraction longer than nine digits is truncated, not rounded.
        ("1700000000.1234567899", 1_700_000_000, 123_456_789),
        ("1700000000.0000000009", 1_700_000_000, 0),
        // Moby parses a signed fraction and carries the negative nanoseconds into the seconds.
        ("1.-5", 0, 950_000_000),
    ] as [(String, Int64, Int64)])
func eventTimestampParsesUnixSecondsWithFraction(value: String, seconds: Int64, nanoseconds: Int64) throws {
    let parsed = try #require(try EventTimestamp.parse(value))
    #expect(parsed.seconds == seconds && parsed.nanoseconds == nanoseconds)
}

@Test(arguments: ["", "-1", "-1.5", "-1.0"])
func eventTimestampTreatsEmptyAndMinusOneAsUnset(value: String) throws {
    #expect(try EventTimestamp.parse(value) == nil)
}

@Test(
    arguments: [
        // The daemon takes only Unix seconds; `docker events` converts durations and RFC 3339 itself.
        ("10m", "strconv.ParseInt: parsing \"10m\": invalid syntax"),
        ("2026-11-14T00:00:00Z", "strconv.ParseInt: parsing \"2026-11-14T00:00:00Z\": invalid syntax"),
        ("abc", "strconv.ParseInt: parsing \"abc\": invalid syntax"),
        (" 1", "strconv.ParseInt: parsing \" 1\": invalid syntax"),
        ("1e3", "strconv.ParseInt: parsing \"1e3\": invalid syntax"),
        (".5", "strconv.ParseInt: parsing \"\": invalid syntax"),
        ("-", "strconv.ParseInt: parsing \"-\": invalid syntax"),
        ("1.", "strconv.ParseInt: parsing \"\": invalid syntax"),
        ("1.x", "strconv.ParseInt: parsing \"x\": invalid syntax"),
        ("1.5.5", "strconv.ParseInt: parsing \"5.5\": invalid syntax"),
        ("99999999999999999999", "strconv.ParseInt: parsing \"99999999999999999999\": value out of range"),
        ("1.99999999999999999999", "strconv.ParseInt: parsing \"99999999999999999999\": value out of range"),
        ("a\"b", "strconv.ParseInt: parsing \"a\\\"b\": invalid syntax"),
    ])
func eventTimestampRejectsMalformedValuesWithMobyMessage(value: String, message: String) {
    #expect(throws: APIError.self) { try EventTimestamp.parse(value) }
    do {
        _ = try EventTimestamp.parse(value)
    } catch let error as APIError {
        #expect(error.status == 400 && error.message == message)
    } catch {
        Issue.record("unexpected error \(error)")
    }
}

@Test func eventWindowRejectsSinceAfterUntilWithRawValues() throws {
    do {
        _ = try EventWindow(since: "200.5", until: "200")
        Issue.record("since after until was accepted")
    } catch let error as APIError {
        #expect(error.status == 400)
        #expect(error.message == "`since` time (200.5) cannot be after `until` time (200)")
    }
    // Equal bounds, and either bound alone, are valid.
    #expect(try EventWindow(since: "200", until: "200").since != nil)
    #expect(try EventWindow(since: "", until: "5").until != nil)
    #expect(try EventWindow(since: "5", until: "").since != nil)
    // An unset `since` (-1) never conflicts, even with a small `until`.
    #expect(try EventWindow(since: "-1", until: "5").since == nil)
}

@Test func eventWindowReportsMalformedBoundBeforeComparing() {
    #expect(throws: APIError.self) { try EventWindow(since: "abc", until: "1") }
    #expect(throws: APIError.self) { try EventWindow(since: "1", until: "abc") }
}

@Test func eventWindowDistinguishesPastFromFutureUntil() throws {
    let now = EventTimestamp(seconds: 1000, nanoseconds: 500_000_000)
    let past = try EventWindow(since: "", until: "1000.4")
    #expect(past.endsInPast(now))
    let future = try EventWindow(since: "", until: "1002.75")
    #expect(!future.endsInPast(now))
    #expect(future.remaining(now) == .seconds(2) + .milliseconds(250))
    // Equal to now is not before now, so the stream opens and ends at once.
    let present = try EventWindow(since: "", until: "1000.5")
    #expect(!present.endsInPast(now) && present.remaining(now) == .zero)
    let open = try EventWindow(since: "5", until: "")
    #expect(!open.endsInPast(now) && open.remaining(now) == nil)
}

@Test func eventTimestampFromDateKeepsFractionalSeconds() {
    let stamp = EventTimestamp(Date(timeIntervalSince1970: 1_700_000_000.25))
    #expect(stamp.seconds == 1_700_000_000 && stamp.nanoseconds == 250_000_000)
}

@Test func eventTimestampWrapsUnixNanoLikeGo() {
    // Go's Time.UnixNano is undefined outside 1678-2262; Moby's comparison wraps the same way.
    #expect(EventTimestamp(seconds: 9_223_372_036, nanoseconds: 0).unixNano == 9_223_372_036_000_000_000)
    #expect(EventTimestamp(seconds: 9_223_372_037, nanoseconds: 0).unixNano < 0)
}
