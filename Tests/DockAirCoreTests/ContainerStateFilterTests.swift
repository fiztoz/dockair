import Foundation
import Testing

@testable import DockAirCore

private func stateFilterURI(_ filters: JSON, options: String = "all=1") throws -> String {
    let encoded = try #require(
        String(decoding: filters.data(), as: UTF8.self).addingPercentEncoding(withAllowedCharacters: .alphanumerics))
    return "/containers/json?" + options + "&filters=" + encoded
}

/// Inject list snapshots in one write; creation/lifecycle work belongs to the
/// native smoke test, not every state-selection permutation.
func stateFilterFixtureRecords(_ fixture: ContainerSizeFixture) async throws -> [String: ContainerRecord] {
    let specs: [(String, String, Int32?)] = [
        ("success", "stopped", 0), ("failure", "stopped", 7), ("unknown", "stopped", nil),
        ("created", "stopped", nil), ("running", "running", 0), ("restarting", "running", 7),
        ("stale", "stopped", 7), ("dead", "stopped", 7), ("finishing", "running", 7), ("foreign", "stopped", 7),
    ]
    var records: [String: ContainerRecord] = [:]
    for (index, spec) in specs.enumerated() {
        let (name, state, code) = spec
        var record = ContainerRecord(
            id: newID(), name: name, runtimeName: name, created: String(format: "2026-01-01T00:00:%02dZ", index),
            config: [
                "Image": "alpine:3.22", "Labels": ["group": .string(index < 2 ? "chosen" : "other")],
                "HostConfig": ["NetworkMode": "none"],
            ],
            platform: "linux/arm64", mounts: [])
        let started = "2026-01-02T00:00:01Z"
        record.observedStart = name == "created" ? nil : started
        if ["running", "stale"].contains(name) { record.observedStart = "2026-01-02T00:00:00Z" }
        record.exitCode = code
        record.finishedAt = code == nil ? nil : "2026-01-02T00:00:02Z"
        record.restartPending = name == "restarting"
        let native: JSON = [
            "id": .string(record.runtimeName),
            "configuration": [
                "labels": ["io.dockair.id": .string(name == "foreign" ? "another-container" : record.id)],
                "initProcess": ["executable": "true", "arguments": [], "environment": []],
                "image": ["descriptor": ["digest": "sha256:fixture"]],
            ],
            "status": ["state": .string(state), "startedDate": name == "created" ? .null : .string(started)],
        ]
        if name != "dead" { await fixture.runtime.replaceSnapshot(record.runtimeName, with: native) }
        await fixture.runtime.setContainerSize(record.runtimeName, Int64(index + 1) * 1000)
        records[name] = record
    }
    try fixture.store.update { snapshot in
        for record in records.values { snapshot.containers[record.id] = record }
    }
    return records
}

@Test func containerStateFiltersSelectStoppedWithoutAll() async throws {
    try await withContainerSizeFixture { f in
        let records = try await listFixtureRecords(f)
        let explicit = try await f.get(#"/containers/json?all=1&filters={"status":["created"]}"#).array
        #expect(explicit.map { $0["Id"].string } == [records[2].id, records[1].id])
        let ordinary = try await f.get("/containers/json").array
        #expect(ordinary.map { $0["Id"].string } == [records[0].id])
        for options in ["", "all=0", "all=false", "limit=0", "limit=-2"] {
            let implicit = try await f.get(stateFilterURI(["status": ["created"]], options: options)).array
            #expect(implicit.map { $0["Id"].string } == [records[2].id, records[1].id])
        }
    }
}

@Test func containerStateFiltersRejectInvalidStatusAndAcceptExited() async throws {
    try await withContainerSizeFixture { f in
        let invalid = await f.gateway.handle(
            try Request(method: "GET", uri: #"/containers/json?filters={"status":["bogus"]}"#))
        #expect(invalid.status == 400)
        let exited = await f.gateway.handle(
            try Request(method: "GET", uri: #"/containers/json?all=1&filters={"exited":["0"]}"#))
        #expect(exited.status == 200)
    }
}

@Test func containerStateFiltersMatchOnlyObservedCurrentRunExits() async throws {
    try await withContainerSizeFixture { f in
        let records = try await stateFilterFixtureRecords(f)
        for (filters, names) in [
            (JSON.object(["exited": ["0"]]), ["success"]),
            (["exited": ["7"]], ["finishing", "dead", "failure"]),
            (["exited": ["0", "7", "7"]], ["finishing", "dead", "failure", "success"]),
            (["exited": ["-1"]], []),
            (["status": ["exited"], "exited": ["7"]], ["finishing", "failure"]),
            (["status": ["dead"], "exited": ["7"]], ["dead"]),
            (["status": ["running", "restarting"], "exited": ["0", "7"]], []),
        ] {
            let rows = try await f.get(stateFilterURI(filters)).array
            #expect(rows.map { $0["Id"].string } == names.map { records[$0]!.id })
        }
        let unknown = try await f.get("/containers/unknown/json")
        #expect(unknown["State"]["ExitCode"] == -1)
        // An unobserved exit and a mismatched prior-run code still have exited status.
        let statuses = try await f.get(stateFilterURI(["status": ["exited"]], options: "")).array
        #expect(
            statuses.map { $0["Id"].string }
                == ["foreign", "finishing", "stale", "unknown", "failure", "success"].map { records[$0]!.id })
    }
}

@Test func containerStateFiltersKeepExitedAllSemanticsAndComposeBeforeLimitSize() async throws {
    try await withContainerSizeFixture { f in
        let records = try await stateFilterFixtureRecords(f)
        for options in ["", "all=0", "limit=0", "limit=-1"] {
            #expect(try await f.get(stateFilterURI(["exited": ["7"]], options: options)).array.isEmpty)
        }
        let latest = try await f.get(stateFilterURI(["exited": ["7"]], options: "limit=1")).array
        #expect(latest.map { $0["Id"].string } == [records["finishing"]!.id])
        let filters: JSON = [
            "status": ["exited"], "exited": ["7"], "label": ["group=chosen"], "before": ["dead"], "since": ["success"],
        ]
        let selected = try await f.get("/v1.41" + stateFilterURI(filters, options: "limit=1&size=1")).array
        #expect(selected.map { $0["Id"].string } == [records["failure"]!.id])
        #expect(selected.first?["SizeRw"] == 2000)
        #expect(await f.runtime.containerSizeQueries == [records["failure"]!.runtimeName])
        let implied = try await f.get(
            "/v1.45" + stateFilterURI(["status": ["exited", "dead"], "exited": ["0", "7"]], options: "")
        ).array
        #expect(implied.map { $0["Id"].string } == ["finishing", "dead", "failure", "success"].map { records[$0]!.id })
    }
}

@Test func containerStateFiltersValidateValuesBeforeNativeReads() async throws {
    try await withContainerSizeFixture { f in
        let reads = await f.runtime.containerListingCalls
        var invalid: [JSON] = [
            ["status": [""]], ["status": ["Exited"]], ["status": ["stopped"]], ["status": ["running", "invalid"]],
            ["exited": [7]], ["exited": ["7": 1]],
        ]
        for code in [
            "", " ", "7 ", " 7", "1.0", "1e2", "0x7", "++7", "--7", String(Int.max) + "0", String(Int.min) + "0",
        ] {
            invalid.append(["exited": [.string(code)]])
        }
        for filters in invalid {
            let response = await f.gateway.handle(
                try Request(method: "GET", uri: stateFilterURI(filters, options: "limit=1&size=1")))
            #expect(response.status == 400)
        }
        #expect(await f.runtime.containerListingCalls == reads)
        #expect(await f.runtime.containerSizeQueries.isEmpty)
    }
}

@Test func containerStateFiltersHandleFilterSetsEmptyGroupsAndSignedIntegers() async throws {
    try await withContainerSizeFixture { f in
        let records = try await stateFilterFixtureRecords(f)
        for filters in [
            JSON.object(["status": []]), ["status": ["created": false, "bogus": false]], ["exited": ["bad": false]],
            ["exited": []],
        ] {
            let rows = try await f.get(stateFilterURI(filters, options: "")).array
            #expect(rows.map { $0["Id"].string } == [records["restarting"]!.id, records["running"]!.id])
        }
        let sets: JSON = [
            "status": ["exited": true, "created": false], "exited": ["7": true, "0": false, "bad": false],
        ]
        let rows = try await f.get(stateFilterURI(sets, options: "")).array
        #expect(rows.map { $0["Id"].string } == [records["finishing"]!.id, records["failure"]!.id])
        for code in ["+0", "-0", "0000"] {
            let rows = try await f.get(stateFilterURI(["exited": [.string(code)]])).array
            #expect(rows.map { $0["Id"].string } == [records["success"]!.id])
        }
        for code in [String(Int.min), String(Int.max), "256"] {
            #expect(try await f.get(stateFilterURI(["exited": [.string(code)]])).array.isEmpty)
        }
        for status in ["paused", "removing"] {
            #expect(try await f.get(stateFilterURI(["status": [.string(status)]], options: "")).array.isEmpty)
        }
    }
}

@Test func containerStateFiltersRequireRecordedStartButAcceptObservedNegativeCodes() throws {
    var record = ContainerRecord(
        id: "id", name: "name", runtimeName: "native", created: "", config: [:], platform: "", mounts: [])
    let filter = try ContainerStateFilter(["exited": ["-1"]])
    record.exitCode = -1
    #expect(!filter.matches(record, native: nil, state: "dead"))
    record.observedStart = ""
    #expect(!filter.matches(record, native: nil, state: "dead"))
    record.observedStart = "2026-01-01T00:00:00Z"
    #expect(filter.matches(record, native: nil, state: "dead"))
    #expect(!filter.matches(record, native: nil, state: "created"))
    let native: JSON = [
        "configuration": ["labels": ["io.dockair.id": "id"]],
        "status": ["state": "stopped", "startedDate": .string(record.observedStart!)],
    ]
    record.restartPending = true
    #expect(!filter.matches(record, native: native, state: dockerContainerState(record, native)))
    record.exitCode = nil
    #expect(!filter.matches(record, native: nil, state: "dead"))
}
