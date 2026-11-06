import Foundation
import Testing

@testable import DockAirCore

private func mountFilterURI(_ filters: JSON, options: String = "all=1") throws -> String {
    let encoded = try #require(
        String(decoding: filters.data(), as: UTF8.self).addingPercentEncoding(withAllowedCharacters: .alphanumerics))
    return "/containers/json?" + options + "&filters=" + encoded
}

/// Static mount snapshots need no host files or repeated create/persist cycles.
func mountFilterFixtureRecords(_ fixture: ContainerSizeFixture) async throws -> [String: ContainerRecord] {
    let named = ResolvedMount(
        type: "volume", name: "cache", source: "/fixture/volumes/cache/_data", destination: "/data", rw: true,
        anonymous: false)
    let bind = ResolvedMount(
        type: "bind", name: "", source: "/fixture/workspace", destination: "/work", rw: false, anonymous: false)
    var secondNamed = named
    secondNamed.destination = "/cache"
    var secondBind = bind
    secondBind.destination = "/project"
    let disk = ResolvedMount(
        type: "volume", name: "database", source: "/fixture/disks/database.ext4", destination: "/var/lib/database",
        rw: true, anonymous: false, filesystem: "ext4")
    let anonymous = ResolvedMount(
        type: "volume", name: String(repeating: "a", count: 64), source: "/fixture/volumes/anonymous/_data",
        destination: "/anonymous", rw: true, anonymous: true)
    let specs: [(String, [ResolvedMount])] = [
        ("named", [named]), ("bind", [bind]), ("both", [secondNamed, secondBind]), ("disk", [disk]),
        ("anonymous", [anonymous]), ("empty", []), ("label-only", []), ("missing", [named]),
    ]
    var records: [String: ContainerRecord] = [:]
    for (index, spec) in specs.enumerated() {
        let (name, mounts) = spec
        let record = ContainerRecord(
            id: newID(), name: name, runtimeName: name, created: String(format: "2026-01-01T00:00:%02dZ", index),
            config: [
                "Image": "alpine:3.22", "HostConfig": ["NetworkMode": "none"],
                "Labels": ["volume": "cache", "group": .string(index < 3 ? "chosen" : "other")],
            ],
            platform: "linux/arm64", mounts: mounts)
        let native: JSON = [
            "id": .string(name),
            "configuration": [
                "labels": ["io.dockair.id": .string(record.id)],
                "initProcess": ["executable": "true", "arguments": [], "environment": []],
                "image": ["descriptor": ["digest": "sha256:fixture"]],
            ],
            "status": [
                "state": .string(name == "named" ? "running" : "stopped"),
                "startedDate": name == "named" ? "2026-01-02T00:00:00Z" : .null,
            ],
        ]
        if name != "missing" { await fixture.runtime.replaceSnapshot(name, with: native) }
        await fixture.runtime.setContainerSize(name, Int64(index + 1) * 1000)
        records[name] = record
    }
    try fixture.store.update { snapshot in
        for record in records.values { snapshot.containers[record.id] = record }
    }
    return records
}

@Test func containerMountFiltersMatchExactNamesBindSourcesAndDestinations() async throws {
    try await withContainerSizeFixture { f in
        let records = try await mountFilterFixtureRecords(f)
        for (value, names) in [
            ("cache", ["missing", "both", "named"]), ("/data", ["missing", "named"]), ("/cache", ["both"]),
            ("/fixture/workspace", ["both", "bind"]), ("/work", ["bind"]), ("/project", ["both"]),
            ("database", ["disk"]), ("/var/lib/database", ["disk"]),
            (String(repeating: "a", count: 64), ["anonymous"]), ("/anonymous", ["anonymous"]),
            ("/fixture/volumes/cache/_data", []), ("/fixture/disks/database.ext4", []),
            ("/fixture/volumes/anonymous/_data", []), ("cach", []), ("CACHE", []), ("/work/", []),
            ("/fixture/work", []), ("aaa", []), (".*", []), ("^cache$", []), ("", []),
        ] {
            let rows = try await f.get(mountFilterURI(["volume": [.string(value)]])).array
            #expect(rows.map { $0["Id"].string } == names.map { records[$0]!.id }, "\(value)")
        }
        #expect(await f.runtime.containerSizeQueries.isEmpty)
    }
}

@Test func containerMountFiltersCombineValuesSetsAndStateSelection() async throws {
    try await withContainerSizeFixture { f in
        let records = try await mountFilterFixtureRecords(f)
        for filters in [
            JSON.object(["volume": ["cache", "/work", "cache"]]),
            ["volume": ["cache": true, "/work": true, "not-mounted": false]],
        ] {
            let rows = try await f.get(mountFilterURI(filters)).array
            #expect(rows.map { $0["Id"].string } == ["missing", "both", "bind", "named"].map { records[$0]!.id })
        }
        for filters in [
            JSON.object(["volume": ["cache"]]), ["volume": []], ["volume": [:]], ["volume": ["not-mounted": false]],
        ] {
            let rows = try await f.get(mountFilterURI(filters, options: "")).array
            #expect(rows.map { $0["Id"].string } == [records["named"]!.id])
        }
        let created = try await f.get(mountFilterURI(["volume": ["cache"], "status": ["created"]], options: "")).array
        #expect(created.map { $0["Id"].string } == [records["both"]!.id])
        let limited = try await f.get(mountFilterURI(["volume": ["cache"]], options: "limit=1")).array
        #expect(limited.map { $0["Id"].string } == [records["missing"]!.id])
    }
}

@Test func containerMountFiltersComposeWithBoundsLabelsLimitAndSize() async throws {
    try await withContainerSizeFixture { f in
        let records = try await mountFilterFixtureRecords(f)
        let filters: JSON = ["volume": ["cache"], "before": ["missing"], "since": ["named"], "label": ["group=chosen"]]
        let rows = try await f.get("/v1.41" + mountFilterURI(filters, options: "limit=1&size=1")).array
        #expect(rows.map { $0["Id"].string } == [records["both"]!.id])
        #expect(rows.first?["SizeRw"] == 3000)
        #expect(await f.runtime.containerSizeQueries == [records["both"]!.runtimeName])
        let missing = try await f.get(
            "/v1.45" + mountFilterURI(["volume": ["cache"], "status": ["dead"]], options: "")
        ).array
        #expect(missing.map { $0["Id"].string } == [records["missing"]!.id])
    }
}

@Test func containerMountFiltersRejectInvalidShapesBeforeNativeReads() async throws {
    try await withContainerSizeFixture { f in
        let reads = await f.runtime.containerListingCalls
        for filters in [
            JSON.object(["volume": "cache"]), ["volume": [7]], ["volume": ["cache": "true"]], ["volume": .null],
        ] {
            let response = await f.gateway.handle(
                try Request(method: "GET", uri: mountFilterURI(filters, options: "limit=1&size=1")))
            #expect(response.status == 400)
        }
        #expect(await f.runtime.containerListingCalls == reads)
        #expect(await f.runtime.containerSizeQueries.isEmpty)
    }
}

@Test func containerMountFiltersUseProjectedNameRatherThanPrivateStorage() {
    var mount = ResolvedMount(
        type: "bind", name: "not-exposed", source: "/host/source", destination: "", rw: true, anonymous: false)
    #expect(mount.docker["Name"] == .null)
    #expect(matchesContainerMounts([mount], ["/host/source"]))
    #expect(!matchesContainerMounts([mount], ["not-exposed"]))
    #expect(!matchesContainerMounts([mount], [""]))
    mount.type = "volume"
    #expect(matchesContainerMounts([mount], ["not-exposed"]))
    #expect(!matchesContainerMounts([mount], ["/host/source"]))
    mount.name = ""
    #expect(matchesContainerMounts([mount], ["/host/source"]))
    #expect(matchesContainerMounts([], nil))
    #expect(matchesContainerMounts([], []))
    #expect(!matchesContainerMounts([], ["cache"]))
}
