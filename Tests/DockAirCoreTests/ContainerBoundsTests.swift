import Foundation
import Testing

@testable import DockAirCore

private func boundsURI(_ filters: JSON, options: String = "all=1") throws -> String {
    let encoded = try #require(
        String(decoding: filters.data(), as: UTF8.self).addingPercentEncoding(withAllowedCharacters: .alphanumerics))
    return "/containers/json?" + options + "&filters=" + encoded
}

@Test func containerBoundsExcludeAnchorsByNameIDAndPrefix() async throws {
    try await withContainerSizeFixture { f in
        let records = try await listFixtureRecords(f)
        for reference in ["middle", "/MIDDLE", records[1].id, String(records[1].id.prefix(12))] {
            for (key, expected) in [("before", records[0].id), ("since", records[2].id)] {
                let uri = try boundsURI(.object([key: [.string(reference)]]))
                let rows = try await f.get(uri).array
                #expect(rows.map { $0["Id"].string } == [expected])
            }
        }
        #expect(
            try await f.get("/v1.41/containers/json?all=1&before=middle").array.first?["Id"].string == records[0].id)
        #expect(try await f.get("/v1.45/containers/json?all=1&since=middle").array.first?["Id"].string == records[2].id)
        // Bounds do not imply --all or a positive limit.
        #expect(try await f.get("/containers/json?since=oldest").array.isEmpty)
        #expect(try await f.get("/containers/json?since=oldest&limit=1").array.first?["Id"].string == records[2].id)
    }
}

@Test func containerBoundsIntersectBeforeOtherFiltersLimitAndSize() async throws {
    try await withContainerSizeFixture { f in
        let records = try await listFixtureRecords(f)
        for (before, since, expected) in [
            ("newest", "oldest", [records[1].id]), ("middle", "middle", []), ("oldest", "newest", []),
        ] {
            let rows = try await f.get("/containers/json?all=1&before=" + before + "&since=" + since).array
            #expect(rows.map { $0["Id"].string } == expected)
        }
        // The newest anchor has group=other, so filtering first would lose it.
        let uri = try boundsURI(["before": ["newest"], "label": ["group=chosen"]], options: "limit=1&size=1")
        let rows = try await f.get(uri).array
        #expect(rows.map { $0["Id"].string } == [records[1].id])
        #expect(rows.first?["SizeRw"] == 2000)
        #expect(await f.runtime.containerSizeQueries == [records[1].runtimeName])
        let nameFiltered = try await f.get(boundsURI(["since": ["oldest"], "name": ["^/middle$"]])).array
        #expect(nameFiltered.map { $0["Id"].string } == [records[1].id])
    }
}

@Test func containerBoundsNormalizeEquivalentSelectorsAndFilterEncodings() async throws {
    try await withContainerSizeFixture { f in
        let records = try await listFixtureRecords(f)
        let duplicateAliases: JSON = ["before": ["middle", "/MIDDLE", .string(records[1].id), "middle"]]
        let uri = try boundsURI(duplicateAliases, options: "all=1&before=" + records[1].id)
        #expect(try await f.get(uri).array.map { $0["Id"].string } == [records[0].id])
        let active = try await f.get(boundsURI(["before": ["middle": true, "missing": false]])).array
        #expect(active.map { $0["Id"].string } == [records[0].id])
        for filters in [JSON.object(["before": []]), ["before": ["missing": false]], ["since": [:]]] {
            #expect(try await f.get(boundsURI(filters)).array.count == 3)
        }
        #expect(try await f.get("/containers/json?all=1&before=&since=").array.count == 3)
    }
}

@Test func containerBoundsRejectBadRequestsBeforeNativeReads() async throws {
    try await withContainerSizeFixture { f in
        _ = try await listFixtureRecords(f)
        let reads = await f.runtime.containerListingCalls
        let badFilters: [(JSON, Int)] = [
            (["before": ["absent"]], 404), (["since": ["absent"]], 404),
            (["before": [""]], 400), (["since": ["oldest", "newest"]], 400),
            (["before": ["middle", "newest"]], 400), (["before": ["middle": "true"]], 400),
        ]
        for (filters, status) in badFilters {
            let response = await f.gateway.handle(try Request(method: "GET", uri: boundsURI(filters)))
            #expect(response.status == status)
        }
        for query in ["before=middle&before=middle", "since=&since=oldest", "filters={}&filters={}"] {
            #expect(await f.gateway.handle(try Request(method: "GET", uri: "/containers/json?" + query)).status == 400)
        }
        let mixed = try boundsURI(["before": ["newest"]], options: "before=oldest")
        #expect(await f.gateway.handle(try Request(method: "GET", uri: mixed)).status == 400)
        #expect(await f.runtime.containerListingCalls == reads)
        #expect(await f.runtime.containerSizeQueries.isEmpty)
    }
}

@Test func containerBoundsUseManagedMetadataEvenWhenAnchorNativeIsMissing() async throws {
    try await withContainerSizeFixture { f in
        let records = try await listFixtureRecords(f)
        try await f.runtime.delete(records[1].runtimeName, force: true)
        let older = try await f.get(boundsURI(["before": ["middle"]])).array
        let newer = try await f.get(boundsURI(["since": ["middle"]])).array
        #expect(older.map { $0["Id"].string } == [records[0].id])
        #expect(newer.map { $0["Id"].string } == [records[2].id])
    }
}

@Test func containerBoundsUseStableTieOrderAndRejectAmbiguousPrefixes() throws {
    var snapshot = Snapshot()
    for (id, name) in [("aaaa0001", "one"), ("aaaa0002", "two"), ("bbbb0003", "three")] {
        snapshot.containers[id] = ContainerRecord(
            id: id, name: name, runtimeName: name, created: "2026-01-01T00:00:00Z", config: [:], platform: "",
            mounts: [])
    }
    let request = try Request(method: "GET", uri: "/containers/json")
    #expect(try containerListWindow(request, filters: ["before": ["two"]], snapshot: snapshot).map(\.name) == ["three"])
    #expect(try containerListWindow(request, filters: ["since": ["two"]], snapshot: snapshot).map(\.name) == ["one"])
    do {
        _ = try containerListWindow(request, filters: ["before": ["aaaa"]], snapshot: snapshot)
        Issue.record("ambiguous anchor must fail")
    } catch let error as APIError {
        #expect(error.status == 409)
    }
}

@Test func containerBoundsResolveFromOneSnapshotAfterLiveMetadataChanges() async throws {
    try await withContainerSizeFixture { f in
        let records = try await listFixtureRecords(f)
        let snapshot = f.store.snapshot()
        try f.store.update { $0.containers.removeValue(forKey: records[1].id) }
        #expect(try snapshot.container("/MIDDLE").id == records[1].id)
        #expect(throws: APIError.self) { try f.store.container("middle") }
        let rows = try containerListWindow(
            Request(method: "GET", uri: "/containers/json?before=middle"), filters: [:], snapshot: snapshot)
        #expect(rows.map(\.id) == [records[0].id])
    }
}
