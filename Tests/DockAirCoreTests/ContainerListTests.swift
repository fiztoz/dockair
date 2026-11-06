import Foundation
import Testing

@testable import DockAirCore

private func listRecord(_ id: String, _ created: String) -> ContainerRecord {
    ContainerRecord(id: id, name: id, runtimeName: id, created: created, config: [:], platform: "", mounts: [])
}

@Test func containerListOrdersExactTimestampsAndLegacyTies() {
    let records = [
        listRecord("older", "2026-01-01T00:00:00.000000001Z"),
        listRecord("newer", "2026-01-01T00:00:00.000000002Z"),
        listRecord("tie-b", "2026-01-01T07:00:00+07:00"),
        listRecord("tie-a", "2026-01-01T00:00:00Z"),
        listRecord("bad-b", "not-a-date"),
        listRecord("bad-a", ""),
    ]
    #expect(newestContainers(records).map(\.id) == ["newer", "older", "tie-a", "tie-b", "bad-a", "bad-b"])
    #expect(newestContainers(Array(records.reversed())).map(\.id) == newestContainers(records).map(\.id))
}

@Test func containerListValidatesLimitsAndUnsupportedSelectors() throws {
    for suffix in ["", "?limit=", "?limit=0", "?limit=-1", "?limit=-9223372036854775808", "?before=&since="] {
        #expect(try containerListLimit(Request(method: "GET", uri: "/containers/json" + suffix)) == nil)
    }
    for (value, limit) in [("1", 1), ("0002", 2), ("%2B3", 3), (String(Int.max), Int.max)] {
        #expect(try containerListLimit(Request(method: "GET", uri: "/containers/json?limit=" + value)) == limit)
    }
    for value in ["no", "1.5", "9223372036854775808", "-9223372036854775809", "%20", "%201", "0x10"] {
        #expect(throws: APIError.self) {
            try containerListLimit(Request(method: "GET", uri: "/containers/json?limit=" + value))
        }
    }
    for query in ["limit=1&limit=1", "limit=&limit=2"] {
        #expect(throws: APIError.self) {
            try containerListLimit(Request(method: "GET", uri: "/containers/json?" + query))
        }
    }
}

/// Explicit creation times separate ordering from random generated Docker IDs.
func listFixtureRecords(_ fixture: ContainerSizeFixture) async throws -> [ContainerRecord] {
    var records: [ContainerRecord] = []
    for (index, name) in ["oldest", "middle", "newest"].enumerated() {
        var record = try await fixture.create(name, labels: ["group": .string(index < 2 ? "chosen" : "other")])
        record.created = "2026-01-01T00:00:0\(index)Z"
        let updated = record
        try fixture.store.update { $0.containers[updated.id] = updated }
        await fixture.runtime.setContainerSize(record.runtimeName, Int64(index + 1) * 1000)
        records.append(record)
    }
    var native = try await fixture.runtime.container(records[0].runtimeName)
    native["status"]["state"] = "running"
    await fixture.runtime.replaceSnapshot(records[0].runtimeName, with: native)
    return records
}

@Test func containerListLimitIncludesStoppedAndCountsMatchingRows() async throws {
    try await withContainerSizeFixture { f in
        let records = try await listFixtureRecords(f)
        for (query, indices) in [
            ("", [0]), ("?limit=", [0]), ("?limit=0", [0]), ("?limit=-2", [0]),
            ("?limit=1", [2]), ("?limit=2", [2, 1]), ("?limit=99", [2, 1, 0]),
            ("?all=1", [2, 1, 0]), ("?all=1&limit=0", [2, 1, 0]), ("?all=1&limit=2", [2, 1]),
        ] {
            let rows = try await f.get("/containers/json" + query).array
            #expect(rows.map { $0["Id"].string } == indices.map { records[$0].id }, "\(query)")
        }
        let filtered = try await f.get(#"/containers/json?limit=1&filters={"label":["group=chosen"]}"#).array
        #expect(filtered.map { $0["Id"].string } == [records[1].id])
        let noMatch = try await f.get(#"/containers/json?limit=1&filters={"name":["^/absent$"]}"#).array
        #expect(noMatch.isEmpty)
    }
}

@Test func containerListLimitRunsBeforeSizeMeasurement() async throws {
    try await withContainerSizeFixture { f in
        let records = try await listFixtureRecords(f)
        let rows = try await f.get(#"/v1.41/containers/json?limit=1&size=1&filters={"label":["group=chosen"]}"#).array
        #expect(rows.count == 1 && rows.first?["Id"].string == records[1].id)
        #expect(rows.first?["SizeRw"] == 2000)
        #expect(await f.runtime.containerSizeQueries == [records[1].runtimeName])
    }
}

@Test func containerListInvalidOptionsFailBeforeNativeReads() async throws {
    try await withContainerSizeFixture { f in
        let reads = await f.runtime.containerListingCalls
        for (query, status) in [
            ("limit=invalid", 400), ("limit=1&limit=2", 400), ("limit=9223372036854775808", 400),
            ("before=container", 501), ("since=container", 501), ("before=&before=container", 501),
        ] {
            let response = await f.gateway.handle(try Request(method: "GET", uri: "/containers/json?" + query))
            #expect(response.status == status)
        }
        #expect(await f.runtime.containerListingCalls == reads)
        #expect(await f.runtime.containerSizeQueries.isEmpty)
    }
}

@Test func containerListNewRecordsPersistFractionalCreationTimes() async throws {
    try await withContainerSizeFixture { f in
        let record = try await f.create("fractional")
        #expect(record.created.range(of: #"\.[0-9]{3}Z$"#, options: .regularExpression) != nil)
        #expect(pruneCreationTime(record.created) != nil)
        #expect(f.store.snapshot().containers[record.id]?.created == record.created)
    }
}
