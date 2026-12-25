import Foundation
import Synchronization
import Testing

@testable import DockAirCore

extension Gateway {
    /// Puts an event with a chosen timestamp into history only, with no live fan-out.
    func recordEvent(
        _ kind: String, _ action: String, _ id: String, at seconds: Int64, labels: JSON = [:]
    ) {
        eventHistory.record([
            "Type": .string(kind), "Action": .string(action),
            "Actor": ["ID": .string(id), "Attributes": labels], "scope": "local",
            "time": .integer(seconds), "timeNano": .integer(seconds * 1_000_000_000),
            "status": .string(action), "id": .string(id),
        ])
    }
}

private func withEventGateway(_ body: (Gateway) async throws -> Void) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(store: try Store(directory: directory), runtime: FixtureRuntime())
    do {
        try await body(gateway)
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

private func eventsRequest(_ query: String = "") throws -> Request {
    try Request(method: "GET", uri: "/events" + (query.isEmpty ? "" : "?" + query))
}

private func encoded(_ filters: String) -> String {
    "filters=" + (filters.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
}

private func ids(_ events: [JSON]) -> [String] { events.map { $0["Actor"]["ID"].string } }

private final class EventLog: Sendable {
    private let storage = Mutex<[JSON]>([])
    func append(_ event: JSON) { storage.withLock { $0.append(event) } }
    var events: [JSON] { storage.withLock { $0 } }
}

private func collect(_ feed: EventFeed, into events: EventLog) -> Task<Void, any Error> {
    Task { try await feed.run { event in events.append(event) } }
}

@Test(
    arguments: [
        ("since=abc", "strconv.ParseInt: parsing \"abc\": invalid syntax"),
        ("until=10m", "strconv.ParseInt: parsing \"10m\": invalid syntax"),
        ("since=1.x", "strconv.ParseInt: parsing \"x\": invalid syntax"),
        ("since=200.5&until=200", "`since` time (200.5) cannot be after `until` time (200)"),
    ])
func eventsRejectMalformedWindowsBeforeSubscribing(query: String, message: String) async throws {
    try await withEventGateway { gateway in
        let response = await gateway.handle(try eventsRequest(query))
        #expect(response.status == 400 && response.stream == nil)
        #expect(try JSON.decode(response.body)["message"].string == message)
        #expect(await gateway.subscribers.isEmpty)
    }
}

@Test func eventsValidateTheWindowBeforeTheFilters() async throws {
    try await withEventGateway { gateway in
        let response = await gateway.handle(try eventsRequest("since=abc&filters=%7B%22bogus%22%3A%5B%22x%22%5D%7D"))
        #expect(response.status == 400)
    }
}

@Test func eventActionFilterSwitchesTheWholeValueSetToPrefixesOnlyForBareFamilies() async throws {
    try await withEventGateway { gateway async throws in
        let all = [
            "start", "health_status: healthy", "health_status: unhealthy", "exec_create: sh", "exec_start",
            "exec_start: sh", "exec_die",
        ]
        for action in all { await gateway.recordEvent("container", action, "c1", at: 100) }
        let cases: [(JSON, [String])] = [
            (["health_status"], ["health_status: healthy", "health_status: unhealthy"]),
            (["exec_create"], ["exec_create: sh"]), (["exec_start"], ["exec_start", "exec_start: sh"]),
            (["health_status: healthy"], ["health_status: healthy"]), (["health_status: heal"], []),
            (["exec_start: sh"], ["exec_start: sh"]), (["exec", "sta", "HEALTH_STATUS"], []),
            (["sta", "exec_create"], ["start", "exec_create: sh"]),
            (["sta": true, "exec_create": false], []), (["exec_start": false], all),
        ]
        for (values, expected) in cases {
            let filters: JSON = ["event": values]
            let query = encoded(String(decoding: try filters.data(), as: UTF8.self))
            let feed = try await gateway.openEvents(try eventsRequest("until=200&" + query))
            #expect(feed.replay.map { $0["Action"].string } == expected, "event filter: \(values)")
        }
    }
}

@Test func eventResourceSelectorsMatchActorPrefixesAndScope() async throws {
    try await withEventGateway { gateway async throws in
        await gateway.recordEvent("network", "create", "n-123", at: 100, labels: ["name": "shared-net", "team": "ci"])
        await gateway.recordEvent("volume", "create", "shared-data", at: 101, labels: ["team": "ci"])
        await gateway.recordEvent("container", "start", "c-456", at: 102, labels: ["name": "shared-app"])
        let all = ["n-123", "shared-data", "c-456"]
        let cases: [(JSON, [String])] = [
            (["network": ["absent", "n-1"]], ["n-123"]), (["volume": ["shared-d"]], ["shared-data"]),
            (["network": ["shared"]], all), (["container": ["shared-a"]], ["c-456"]),
            (
                [
                    "type": ["network"], "network": ["shared"], "volume": ["n-"], "label": ["team=ci"],
                    "event": ["create"],
                ], ["n-123"]
            ),
            (["volume": ["shared-d"], "network": ["shared-net"]], []), (["network": ["-net"]], []),
            (["scope": ["swarm", "local"], "volume": ["": true]], all), (["scope": ["LOCAL"]], []),
            (["scope": ["swarm"]], []), (["network": ["absent": false], "volume": []], all),
        ]
        for (filters, expected) in cases {
            let json = String(decoding: try filters.data(), as: UTF8.self)
            let feed = try await gateway.openEvents(try eventsRequest("since=1&until=200&" + encoded(json)))
            #expect(ids(feed.replay) == expected, "filters: \(json)")
        }
    }
}

@Test func eventResourceSelectorsUseActualNetworkNameAcrossReplayAndLiveRemoval() async throws {
    try await withEventGateway { gateway async throws in
        let created = await gateway.handle(
            try Request(
                method: "POST", uri: "/networks/create",
                body: JSON.object([
                    "Name": "fixture-net", "Labels": ["name": "not-the-actor", "type": "not-the-driver", "team": "ci"],
                ]).data()))
        try #require(created.status == 201)
        let id = try JSON.decode(created.body)["Id"].string
        let feed = try await gateway.openEvents(
            try eventsRequest("since=0&" + encoded(#"{"network":["fixture-"],"scope":["local"],"type":["network"]}"#)))
        try #require(feed.live != nil)
        await gateway.emit("volume", "create", "fixture-net")
        let removed = await gateway.handle(try Request(method: "DELETE", uri: "/networks/" + id))
        try #require(removed.status == 204)
        feed.live?.finish()
        let written = EventLog()
        try await feed.run { written.append($0) }
        #expect(written.events.map { $0["Action"].string } == ["create", "destroy"])
        #expect(ids(written.events) == [id, id])
        for event in written.events {
            #expect(event["Actor"]["Attributes"] == ["name": "fixture-net", "type": "bridge", "team": "ci"])
        }
        for (labels, expected) in [
            (["name=fixture-net", "type=bridge"], [id, id]), (["name=not-the-actor"], []),
            (["type=not-the-driver"], []),
        ] {
            let filters: JSON = ["type": ["network"], "label": .strings(labels)]
            let query = encoded(String(decoding: try filters.data(), as: UTF8.self))
            let replay = try await gateway.openEvents(try eventsRequest("since=0&" + query))
            replay.live?.finish()
            #expect(ids(replay.replay) == expected)
        }
        try await eventually { await gateway.subscribers.isEmpty }
    }
}

@Test func imageEventFiltersUseExactPublishedIdentityOrFamiliarRepository() async throws {
    try await withEventGateway { gateway async throws in
        let digest = "sha256:" + String(repeating: "a", count: 64)
        let ref = "index.docker.io/library/alpine:3.22@" + digest
        await gateway.recordEvent("image", "untag", digest, at: 100, labels: ["name": .string(ref), "image": "wrong"])
        await gateway.recordEvent(
            "container", "create", "abc123", at: 101, labels: ["name": "wrong", "image": "alpine:edge"])
        await gateway.recordEvent("network", "create", "net", at: 102, labels: ["image": "localhost:5000/team/base:v1"])
        await gateway.recordEvent("image", "load", "library/team/base:v1", at: 103)
        await gateway.recordEvent("container", "start", "c2", at: 104, labels: ["image": "BAD::tag"])
        await gateway.recordEvent("volume", "create", "e\u{301}", at: 105)
        let cases: [([String], [String])] = [
            (["alpine"], [digest, "abc123"]), ([ref], [digest]), (["alpine:3.22"], []),
            (["docker.io/library/alpine"], []), (["wrong", "alp", "abc"], []),
            ([digest, "abc123"], [digest, "abc123"]), (["sha256"], [digest]),
            (["localhost:5000/team/base", "library/team/base"], ["net", "library/team/base:v1"]),
            (["BAD::tag"], ["c2"]), (["BAD", "é"], []), ([""], ["library/team/base:v1", "e\u{301}"]),
        ]
        for (values, expected) in cases {
            let filters: JSON = ["image": .strings(values)]
            let feed = try await gateway.openEvents(
                try eventsRequest("until=200&" + encoded(String(decoding: try filters.data(), as: UTF8.self))))
            #expect(ids(feed.replay) == expected, "image selectors: \(values)")
        }
    }
}

@Test func imageEventFilterUsesCreateSnapshotsAcrossReplayAndLiveRemoval() async throws {
    try await withEventGateway { gateway async throws in
        let body: JSON = ["Image": "alpine:3.22", "Labels": ["image": "wrong"]]
        let request = try Request(method: "POST", uri: "/containers/create", body: body.data())
        let first = await gateway.handle(request)
        try #require(first.status == 201)
        let firstID = try JSON.decode(first.body)["Id"].string
        try #require(await gateway.handle(try Request(method: "DELETE", uri: "/containers/" + firstID)).status == 204)
        let feed = try await gateway.openEvents(
            try eventsRequest("since=0&" + encoded(#"{"image":["alpine"],"type":["container"],"event":["create"]}"#)))
        await gateway.emit("container", "create", "irrelevant", labels: ["image": "alpine-extra"])
        let second = await gateway.handle(request)
        try #require(second.status == 201)
        let secondID = try JSON.decode(second.body)["Id"].string
        feed.live?.finish()
        let written = EventLog()
        try await feed.run { written.append($0) }
        #expect(ids(written.events) == [firstID, secondID])
    }
}

@Test func eventsWithoutABoundAreLiveOnly() async throws {
    try await withEventGateway { gateway in
        await gateway.recordEvent("container", "start", "old", at: 100)
        let feed = try await gateway.openEvents(try eventsRequest())
        #expect(feed.replay.isEmpty && feed.deadline == nil)
        #expect(await gateway.subscribers.count == 1)
        feed.live?.finish()
        try await eventually { await gateway.subscribers.isEmpty }
    }
}

@Test func gatewayRecordsEventsWithoutAnySubscriber() async throws {
    try await withEventGateway { gateway in
        await gateway.emit("container", "create", "quiet")
        let history = await gateway.eventHistory.events
        #expect(ids(history) == ["quiet"])
        #expect(history[0]["timeNano"].int > 1_700_000_000_000_000_000)
    }
}

@Test func eventsWithAPastUntilReplayBufferedHistoryThenEnd() async throws {
    try await withEventGateway { gateway in
        for (index, second) in [100, 200, 300].enumerated() {
            await gateway.recordEvent("container", "start", "e\(index)", at: Int64(second))
        }
        let window = try await gateway.openEvents(try eventsRequest("since=150&until=250"))
        #expect(window.live == nil && window.deadline == nil)
        #expect(await gateway.subscribers.isEmpty)
        let written = EventLog()
        try await window.run { event in written.append(event) }
        #expect(ids(written.events) == ["e1"])

        let untilOnly = try await gateway.openEvents(try eventsRequest("until=250"))
        let all = EventLog()
        try await untilOnly.run { event in all.append(event) }
        #expect(ids(all.events) == ["e0", "e1"])

        let empty = try await gateway.openEvents(try eventsRequest("since=1&until=50"))
        #expect(empty.replay.isEmpty && empty.live == nil)
        #expect(await gateway.subscribers.isEmpty)
    }
}

@Test func eventsWithAFutureUntilStreamLiveEventsAndEndAtTheDeadline() async throws {
    try await withEventGateway { gateway in
        await gateway.recordEvent("container", "start", "buffered", at: 100)
        let until = Date().timeIntervalSince1970 + 0.8
        let clock = ContinuousClock()
        let started = clock.now
        // Without `since`, Moby still replays everything buffered up to `until`.
        let feed = try await gateway.openEvents(try eventsRequest("until=" + String(format: "%.3f", until)))
        #expect(ids(feed.replay) == ["buffered"])
        let deadline = try #require(feed.deadline)
        #expect(deadline > .milliseconds(300) && deadline <= .milliseconds(900))
        let written = EventLog()
        let running = collect(feed, into: written)
        await gateway.emit("container", "die", "live")
        try await running.value
        let elapsed = started.duration(to: clock.now)
        #expect(elapsed >= .milliseconds(500) && elapsed < .seconds(30))
        #expect(ids(written.events) == ["buffered", "live"])
        try await eventually { await gateway.subscribers.isEmpty }
    }
}

// The largest accepted `until` must neither trap in the deadline arithmetic nor end early.
@Test(arguments: ["99999999999", "9223372036854775807.999999999"])
func eventsWithAnUntilFarInTheFutureStayOpenUntilTheClientLeaves(until: String) async throws {
    try await withEventGateway { gateway in
        let feed = try await gateway.openEvents(try eventsRequest("since=0&until=" + until))
        let running = collect(feed, into: EventLog())
        try await Task.sleep(for: .milliseconds(100))
        #expect(await gateway.subscribers.count == 1)
        running.cancel()
        _ = await running.result
        try await eventually { await gateway.subscribers.isEmpty }
    }
}

@Test func sinceReplaysHistoryThenKeepsStreaming() async throws {
    try await withEventGateway { gateway in
        for index in 0..<3 { await gateway.emit("container", "create", "h\(index)") }
        let feed = try await gateway.openEvents(try eventsRequest("since=0"))
        #expect(feed.deadline == nil && feed.live != nil)
        let written = EventLog()
        let running = collect(feed, into: written)
        for index in 0..<3 { await gateway.emit("container", "start", "l\(index)") }
        try await eventually { written.events.count == 6 }
        running.cancel()
        _ = await running.result
        #expect(ids(written.events) == ["h0", "h1", "h2", "l0", "l1", "l2"])
        try await eventually { await gateway.subscribers.isEmpty }
    }
}

@Test func replayAndLiveStreamNeitherLoseNorRepeatEventsAtTheBoundary() async throws {
    try await withEventGateway { gateway in
        // Subscribing after every possible number of events of a 60-event stream
        // (below the 64-event live buffer) must yield each event exactly once.
        for split in 0...60 {
            let prefix = "s\(split)-"
            for index in 0..<split { await gateway.emit("container", "start", prefix + String(index)) }
            let feed = try await gateway.openEvents(
                try eventsRequest("since=0&" + encoded("{\"container\":[\"\(prefix)\"]}")))
            #expect(feed.replay.count == split)
            let written = EventLog()
            let running = collect(feed, into: written)
            for index in split..<60 { await gateway.emit("container", "start", prefix + String(index)) }
            try await eventually { written.events.count >= 60 }
            running.cancel()
            _ = await running.result
            #expect(ids(written.events) == (0..<60).map { prefix + String($0) })
        }
    }
}

@Test func subscribingWhileEventsAreBeingEmittedLosesAndRepeatsNothing() async throws {
    try await withEventGateway { gateway in
        for round in 0..<20 {
            let prefix = "c\(round)-"
            let emitter = Task {
                for index in 0..<60 {
                    await gateway.emit("container", "start", prefix + String(index))
                    if index % 4 == 0 { await Task.yield() }
                }
            }
            let feed = try await gateway.openEvents(
                try eventsRequest("since=0&" + encoded("{\"container\":[\"\(prefix)\"]}")))
            let written = EventLog()
            let running = collect(feed, into: written)
            await emitter.value
            try await eventually { written.events.count >= 60 }
            running.cancel()
            _ = await running.result
            #expect(ids(written.events) == (0..<60).map { prefix + String($0) })
        }
    }
}

@Test func fullRingReplayDoesNotOverflowTheLiveBuffer() async throws {
    try await withEventGateway { gateway in
        for index in 0..<300 { await gateway.emit("container", "start", "r\(index)") }
        #expect(await gateway.eventHistory.events.count == EventHistory.capacity)
        let feed = try await gateway.openEvents(try eventsRequest("since=0"))
        #expect(feed.replay.count == 256 && ids(feed.replay).first == "r44" && ids(feed.replay).last == "r299")
        #expect(await gateway.subscribers.count == 1)
        let written = EventLog()
        let running = collect(feed, into: written)
        await gateway.emit("container", "die", "live")
        try await eventually { written.events.count == 257 }
        #expect(await gateway.subscribers.count == 1)
        running.cancel()
        _ = await running.result
        #expect(ids(written.events) == (44..<300).map { "r\($0)" } + ["live"])
    }
}

@Test func liveEventBufferCountsOnlyMatchesForEachSubscriber() async throws {
    try await withEventGateway { gateway in
        // Don't start either reader: queue pressure is deterministic, independent of socket speed.
        await gateway.emit("container", "health_status: unhealthy", "replayed")
        let health = try await gateway.openEvents(
            try eventsRequest("since=0&" + encoded(#"{"event":["health_status"]}"#)))
        let starts = try await gateway.openEvents(try eventsRequest(encoded(#"{"event":["start"]}"#)))
        await gateway.emit("container", "health_status: healthy", "live-1")
        for i in 0..<64 { await gateway.emit("container", "start", "s\(i)") }
        #expect(await gateway.subscribers.count == 2)
        await gateway.emit("container", "start", "overflow")
        #expect(await gateway.subscribers.count == 1)
        await gateway.emit("container", "health_status: unhealthy", "live-2")
        health.live?.finish()
        starts.live?.finish()

        let healthLog = EventLog()
        try await health.run { healthLog.append($0) }
        #expect(ids(healthLog.events) == ["replayed", "live-1", "live-2"])
        let startLog = EventLog()
        try await starts.run { startLog.append($0) }
        #expect(ids(startLog.events) == (0..<64).map { "s\($0)" })
        #expect(await gateway.eventHistory.events.count == 68)
        try await eventually { await gateway.subscribers.isEmpty }
    }
}

@Test func liveSubscribersThatFallBehindAreStillDisconnected() async throws {
    try await withEventGateway { gateway in
        let feed = try await gateway.openEvents(try eventsRequest("since=0"))
        for index in 0..<64 { await gateway.emit("container", "start", "n\(index)") }
        #expect(await gateway.subscribers.count == 1)
        await gateway.emit("container", "start", "overflow")
        #expect(await gateway.subscribers.isEmpty)
        let written = EventLog()
        try await feed.run { event in written.append(event) }
        #expect(written.events.count == 64)
    }
}

@Test func eventFiltersApplyToReplayedAndLiveEvents() async throws {
    try await withEventGateway { gateway in
        await gateway.recordEvent("container", "die", "keep-1", at: 100, labels: ["name": "web", "tier": "front"])
        await gateway.recordEvent("container", "start", "drop-start", at: 101, labels: ["name": "web"])
        await gateway.recordEvent("network", "create", "drop-net", at: 102)
        await gateway.recordEvent("container", "die", "drop-name", at: 103, labels: ["name": "db"])
        await gateway.recordEvent("container", "die", "keep-2", at: 104, labels: ["name": "web", "tier": "front"])
        let query =
            "since=0&" + encoded(#"{"type":["container"],"event":["die"],"container":["web"],"label":["tier=front"]}"#)
        let feed = try await gateway.openEvents(try eventsRequest(query))
        #expect(ids(feed.replay) == ["keep-1", "keep-2"])
        let written = EventLog()
        let running = collect(feed, into: written)
        await gateway.emit("container", "start", "live-start", labels: ["name": "web", "tier": "front"])
        await gateway.emit("container", "die", "live-die", labels: ["name": "web", "tier": "front"])
        await gateway.emit("container", "die", "live-other", labels: ["name": "db", "tier": "front"])
        try await eventually { written.events.count == 3 }
        running.cancel()
        _ = await running.result
        #expect(ids(written.events) == ["keep-1", "keep-2", "live-die"])
    }
}
