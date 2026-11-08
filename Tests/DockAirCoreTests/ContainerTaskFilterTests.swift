import Foundation
import Testing

@testable import DockAirCore

private func taskFilterURI(_ filters: JSON, options: String = "all=1") throws -> String {
    let encoded = try #require(
        String(decoding: filters.data(), as: UTF8.self).addingPercentEncoding(withAllowedCharacters: .alphanumerics))
    return "/containers/json?" + options + "&filters=" + encoded
}

private let newestFirst = [
    "missing", "unmanaged", "multi", "frontend", "isolated", "legacy", "bridge-stopped", "bridge-running",
]

@Test func containerTaskFilterParsesMobyBooleanValues() throws {
    #expect(try containerTaskFilter([:]) == nil)
    for values in [["true"], ["1"], ["true", "1", "true"]] {
        #expect(try containerTaskFilter(["is-task": values]) == true)
    }
    for values in [["false"], ["0"], ["0", "false"]] {
        #expect(try containerTaskFilter(["is-task": values]) == false)
    }
    for (values, message) in [
        ([], "invalid filter 'is-task'"), (["true", "false"], "invalid filter 'is-task=[false true]'"),
        (["1", "0"], "invalid filter 'is-task=[0 1]'"), (["yes"], "invalid filter 'is-task=[yes]'"),
        (["TRUE"], "invalid filter 'is-task=[TRUE]'"), (["true", "bogus"], "invalid filter 'is-task=[bogus true]'"),
        ([""], "invalid filter 'is-task=[]'"),
    ] {
        let error = #expect(throws: APIError.self, "\(values)") { try containerTaskFilter(["is-task": values]) }
        #expect(error?.status == 400 && error?.message == message)
    }
}

@Test func containerTaskAndIsolationFiltersFollowLinuxMoby() async throws {
    try await withContainerSizeFixture { f in
        let records = try await networkFilterFixtureRecords(f)
        let ids = { (names: [String]) in names.map { records[$0]!.id } }
        for filters in [
            JSON.object(["is-task": ["true"]]), ["is-task": ["1"]], ["is-task": ["true", "1"]],
            ["is-task": ["true": true, "false": false]], ["is-task": ["true"], "isolation": ["default"]],
        ] {
            #expect(try await f.get(taskFilterURI(filters)).array.isEmpty, "\(filters)")
            #expect(try await f.get(taskFilterURI(filters, options: "limit=3")).array.isEmpty, "\(filters)")
        }
        for filters in [
            JSON.object(["is-task": ["false"]]), ["is-task": ["0", "false"]], ["is-task": ["true": false, "0": true]],
            ["isolation": ["default"]], ["isolation": ["hyperv", "process"]], ["isolation": ["", ".*", "anything"]],
            ["isolation": []], ["isolation": [:]], ["isolation": ["default": false]],
            ["isolation": ["process"], "is-task": ["false"]],
        ] {
            let rows = try await f.get(taskFilterURI(filters)).array
            #expect(rows.map { $0["Id"].string } == ids(newestFirst), "\(filters)")
        }
        let running = try await f.get(taskFilterURI(["is-task": ["false"], "isolation": ["hyperv"]], options: ""))
        #expect(running.array.map { $0["Id"].string } == ids(["bridge-running"]))
        let combined = try await f.get(
            taskFilterURI(["is-task": ["false"], "isolation": ["process"], "network": ["bridge"]], options: "limit=2")
        )
        #expect(combined.array.map { $0["Id"].string } == ids(["legacy", "bridge-stopped"]))
    }
}

@Test func containerTaskFiltersRejectInvalidValuesBeforeNativeReads() async throws {
    try await withContainerSizeFixture { f in
        _ = try await networkFilterFixtureRecords(f)
        let reads = await f.runtime.containerListingCalls
        for filters in [
            JSON.object(["is-task": []]), ["is-task": [:]], ["is-task": ["true": false]],
            ["is-task": ["true", "false"]],
            ["is-task": ["yes"]], ["is-task": ["true", "bogus"]], ["is-task": "true"], ["is-task": [.bool(true)]],
            ["is-task": .null], ["isolation": "default"], ["isolation": [7]], ["isolation": ["default": "true"]],
        ] {
            let response = await f.gateway.handle(
                try Request(method: "GET", uri: taskFilterURI(filters, options: "limit=1&size=1")))
            #expect(response.status == 400, "\(filters)")
        }
        let missing = await f.gateway.handle(
            try Request(method: "GET", uri: taskFilterURI(["is-task": ["true"], "before": ["not-a-container"]])))
        #expect(missing.status == 404)
        #expect(await f.runtime.containerListingCalls == reads)
        #expect(await f.runtime.containerSizeQueries.isEmpty)
    }
}
