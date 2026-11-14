import Testing

@testable import DockAirCore

private func historyEvent(_ index: Int64, kind: String = "container", action: String = "start") -> JSON {
    [
        "Type": .string(kind), "Action": .string(action), "Actor": ["ID": .string("e\(index)"), "Attributes": [:]],
        "timeNano": .integer(index * 1_000_000_000), "time": .integer(index),
    ]
}

private func recorded(_ range: ClosedRange<Int64>) -> EventHistory {
    var history = EventHistory()
    for index in range { history.record(historyEvent(index)) }
    return history
}

private func ids(_ events: [JSON]) -> [String] { events.map { $0["Actor"]["ID"].string } }

@Test func eventHistoryKeepsTheNewest256EventsInOrder() {
    #expect(EventHistory.capacity == 256)
    var history = recorded(1...256)
    #expect(history.events.count == 256 && ids(history.events).first == "e1")
    history.record(historyEvent(257))
    #expect(history.events.count == 256)
    #expect(ids(history.events).first == "e2" && ids(history.events).last == "e257")
    for index in 258...600 { history.record(historyEvent(Int64(index))) }
    #expect(history.events.count == 256)
    #expect(ids(history.events) == (345...600).map { "e\($0)" })
}

@Test func eventHistoryReplayNeedsASinceOrUntilBound() throws {
    let history = recorded(1...5)
    #expect(history.replay(try EventWindow(since: "", until: "")) { _ in true }.isEmpty)
}

@Test func eventHistoryReplayBoundsAreInclusiveAndOldestFirst() throws {
    let history = recorded(1...10)
    let between = history.replay(try EventWindow(since: "3", until: "6")) { _ in true }
    #expect(ids(between) == ["e3", "e4", "e5", "e6"])
    let sinceOnly = history.replay(try EventWindow(since: "8.000000001", until: "")) { _ in true }
    #expect(ids(sinceOnly) == ["e9", "e10"])
    let untilOnly = history.replay(try EventWindow(since: "", until: "2.5")) { _ in true }
    #expect(ids(untilOnly) == ["e1", "e2"])
    let everything = history.replay(try EventWindow(since: "0", until: "")) { _ in true }
    #expect(ids(everything).count == 10)
    #expect(history.replay(try EventWindow(since: "11", until: "")) { _ in true }.isEmpty)
    #expect(history.replay(try EventWindow(since: "", until: "0.5")) { _ in true }.isEmpty)
}

@Test func eventHistoryReplayTreatsUntilAtOrBeforeTheEpochAsUnbounded() throws {
    // Moby's `untilNanoUnix > 0` guard: `until=0` selects the whole buffer.
    let history = recorded(1...3)
    #expect(ids(history.replay(try EventWindow(since: "", until: "0")) { _ in true }).count == 3)
}

@Test func eventHistoryReplayAppliesTheFilterToBufferedEvents() throws {
    var history = EventHistory()
    history.record(historyEvent(1, kind: "container", action: "die"))
    history.record(historyEvent(2, kind: "network", action: "create"))
    history.record(historyEvent(3, kind: "container", action: "start"))
    history.record(historyEvent(4, kind: "container", action: "die"))
    let window = try EventWindow(since: "2", until: "")
    let dies = history.replay(window) { $0["Type"].string == "container" && $0["Action"].string == "die" }
    #expect(ids(dies) == ["e4"])
    #expect(ids(history.replay(window) { _ in false }).isEmpty)
}

@Test func eventHistoryReplayStopsAtTheFirstEventOlderThanSince() throws {
    // Moby scans newest to oldest and breaks, so an out-of-order older entry hides what precedes it.
    var history = EventHistory()
    for index in [1, 5, 2, 6] as [Int64] { history.record(historyEvent(index)) }
    #expect(ids(history.replay(try EventWindow(since: "3", until: "")) { _ in true }) == ["e6"])
}
