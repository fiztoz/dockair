import Foundation
import Testing

@testable import DockAirCore

private func networkFilterURI(_ filters: JSON, options: String = "all=1") throws -> String {
    let encoded = try #require(
        String(decoding: filters.data(), as: UTF8.self).addingPercentEncoding(withAllowedCharacters: .alphanumerics))
    return "/containers/json?" + options + "&filters=" + encoded
}

let networkFilterFrontendID = String(repeating: "1", count: 64)
let networkFilterBackendID = "1" + String(repeating: "2", count: 63)

/// Static membership snapshots need no native networks, helpers or create cycles.
func networkFilterFixtureRecords(_ fixture: ContainerSizeFixture) async throws -> [String: ContainerRecord] {
    let specs: [(String, JSON)] = [
        ("bridge-running", ["NetworkMode": "bridge"]), ("bridge-stopped", ["NetworkMode": "bridge"]),
        ("legacy", .null), ("isolated", ["NetworkMode": "none"]),
        ("frontend", ["NetworkMode": "frontend"]), ("multi", ["NetworkMode": "frontend"]),
        ("unmanaged", ["NetworkMode": "apple-net"]), ("missing", ["NetworkMode": "backend"]),
    ]
    let endpoints: [String: JSON] = [
        "frontend": ["frontend": ["Aliases": ["web"]]], "multi": ["frontend": [:], "backend": [:]],
        "missing": ["backend": [:]],
    ]
    var records: [String: ContainerRecord] = [:]
    for (index, spec) in specs.enumerated() {
        let (name, host) = spec
        var config: JSON = [
            "Image": "alpine:3.22",
            "Labels": ["group": .string(["multi", "unmanaged"].contains(name) ? "chosen" : "other")],
        ]
        if host != .null { config["HostConfig"] = host }
        if let endpoint = endpoints[name] { config["NetworkingConfig"] = ["EndpointsConfig": endpoint] }
        let record = ContainerRecord(
            id: newID(), name: name, runtimeName: name, created: String(format: "2026-01-01T00:00:%02dZ", index),
            config: config, platform: "linux/arm64", mounts: [])
        let running = name == "bridge-running"
        let native: JSON = [
            "id": .string(name),
            "configuration": [
                "labels": ["io.dockair.id": .string(record.id)],
                "initProcess": ["executable": "true", "arguments": [], "environment": []],
                "image": ["descriptor": ["digest": "sha256:fixture"]],
            ],
            "status": [
                "state": .string(running ? "running" : "stopped"),
                "startedDate": running ? "2026-01-02T00:00:00Z" : .null,
                "networks": running
                    ? [["network": "default", "ipv4Address": "192.168.64.9/24", "ipv4Gateway": "192.168.64.1"]] : [],
            ],
        ]
        if name != "missing" { await fixture.runtime.replaceSnapshot(name, with: native) }
        await fixture.runtime.setContainerSize(name, Int64(index + 1) * 1000)
        records[name] = record
    }
    try fixture.store.update { snapshot in
        for (id, name) in [(networkFilterFrontendID, "frontend"), (networkFilterBackendID, "backend")] {
            snapshot.networks[id] = [
                "ID": .string(id), "Name": .string(name), "Created": "2026-01-01T00:00:00Z", "Labels": [:],
                "Internal": false,
            ]
        }
        for record in records.values { snapshot.containers[record.id] = record }
    }
    return records
}

@Test func containerNetworkFiltersMatchExactNamesAndExposedIDPrefixes() async throws {
    try await withContainerSizeFixture { f in
        let records = try await networkFilterFixtureRecords(f)
        let bridge = ["legacy", "bridge-stopped", "bridge-running"]
        for (value, names) in [
            ("bridge", bridge), ("dockair-default", bridge), ("dockair", bridge), ("none", ["isolated"]),
            ("frontend", ["multi", "frontend"]), (networkFilterFrontendID, ["multi", "frontend"]),
            (String(networkFilterFrontendID.prefix(12)), ["multi", "frontend"]),
            ("1", ["missing", "multi", "frontend"]),
            ("12", ["missing", "multi"]), ("backend", ["missing", "multi"]), ("apple-net", ["unmanaged"]),
            ("apple", ["unmanaged"]), ("default", []), ("BRIDGE", []), ("front", []), ("frontend ", []),
            ("web", []), (".*", []), ("", ["missing", "unmanaged", "multi", "frontend"] + bridge),
        ] {
            let rows = try await f.get(networkFilterURI(["network": [.string(value)]])).array
            #expect(rows.map { $0["Id"].string } == names.map { records[$0]!.id }, "\(value)")
        }
        #expect(await f.runtime.containerSizeQueries.isEmpty)
    }
}

@Test func containerNetworkFiltersCombineValuesSetsAndStateSelection() async throws {
    try await withContainerSizeFixture { f in
        let records = try await networkFilterFixtureRecords(f)
        for filters in [
            JSON.object(["network": ["none", "backend", "none"]]),
            ["network": ["none": true, "backend": true, "bridge": false]],
        ] {
            let rows = try await f.get(networkFilterURI(filters)).array
            #expect(rows.map { $0["Id"].string } == ["missing", "multi", "isolated"].map { records[$0]!.id })
        }
        for filters in [
            JSON.object(["network": ["bridge"]]), ["network": []], ["network": [:]], ["network": ["frontend": false]],
        ] {
            let rows = try await f.get(networkFilterURI(filters, options: "")).array
            #expect(rows.map { $0["Id"].string } == [records["bridge-running"]!.id])
        }
        #expect(try await f.get(networkFilterURI(["network": ["frontend"]], options: "")).array.isEmpty)
        let created = try await f.get(
            networkFilterURI(["network": ["backend"], "status": ["created"]], options: "")
        ).array
        #expect(created.map { $0["Id"].string } == [records["multi"]!.id])
        let limited = try await f.get(networkFilterURI(["network": ["bridge"]], options: "limit=1")).array
        #expect(limited.map { $0["Id"].string } == [records["legacy"]!.id])
    }
}

@Test func containerNetworkFiltersComposeWithBoundsLabelsLimitAndSize() async throws {
    try await withContainerSizeFixture { f in
        let records = try await networkFilterFixtureRecords(f)
        let filters: JSON = [
            "network": ["1", "apple-net"], "before": ["missing"], "since": ["frontend"], "label": ["group=chosen"],
        ]
        let rows = try await f.get("/v1.41" + networkFilterURI(filters, options: "limit=1&size=1")).array
        #expect(rows.map { $0["Id"].string } == [records["unmanaged"]!.id])
        #expect(rows.first?["SizeRw"] == 7000)
        #expect(await f.runtime.containerSizeQueries == [records["unmanaged"]!.runtimeName])
        let missing = try await f.get(
            "/v1.45"
                + networkFilterURI(["network": [.string(networkFilterBackendID)], "status": ["dead"]], options: "")
        ).array
        #expect(missing.map { $0["Id"].string } == [records["missing"]!.id])
    }
}

@Test func containerNetworkFiltersRejectInvalidShapesBeforeNativeReads() async throws {
    try await withContainerSizeFixture { f in
        let reads = await f.runtime.containerListingCalls
        for filters in [
            JSON.object(["network": "bridge"]), ["network": [7]], ["network": ["bridge": "true"]], ["network": .null],
        ] {
            let response = await f.gateway.handle(
                try Request(method: "GET", uri: networkFilterURI(filters, options: "limit=1&size=1")))
            #expect(response.status == 400)
        }
        #expect(await f.runtime.containerListingCalls == reads)
        #expect(await f.runtime.containerSizeQueries.isEmpty)
    }
}

@Test func containerNetworkFiltersUsePersistedMembershipRatherThanLiveAttachments() {
    let networks: [String: JSON] = [
        networkFilterFrontendID: ["ID": .string(networkFilterFrontendID), "Name": "frontend"]
    ]
    var record = ContainerRecord(
        id: newID(), name: "stopped", runtimeName: "stopped", created: "2026-01-01T00:00:00Z",
        config: ["HostConfig": ["NetworkMode": "frontend"]], platform: "linux/arm64", mounts: [])
    #expect(
        networkSettings(record, nil, networks: networks)["Networks"]["frontend"]["NetworkID"].string
            == networkFilterFrontendID)
    #expect(matchesContainerNetworks(record, networks: networks, ["frontend"]))
    #expect(matchesContainerNetworks(record, networks: networks, ["1111"]))
    // A removed network record leaves only Apple's name-addressed identity.
    #expect(matchesContainerNetworks(record, networks: [:], ["front"]))
    #expect(!matchesContainerNetworks(record, networks: [:], ["1111"]))
    record.config = ["HostConfig": ["NetworkMode": "none"]]
    #expect(matchesContainerNetworks(record, networks: networks, ["none"]))
    #expect(!matchesContainerNetworks(record, networks: networks, [""]))
    record.config = [:]
    #expect(matchesContainerNetworks(record, networks: [:], ["bridge"]))
    #expect(matchesContainerNetworks(record, networks: [:], nil))
    #expect(matchesContainerNetworks(record, networks: [:], []))
    #expect(!matchesContainerNetworks(record, networks: [:], ["none"]))
}

private func stoppedEndpoint(_ id: String) -> JSON {
    ["NetworkID": .string(id), "EndpointID": "", "Gateway": "", "IPAddress": "", "IPPrefixLen": 0, "MacAddress": ""]
}

@Test func containerListAndInspectProjectConfiguredNetworksInEveryState() async throws {
    try await withContainerSizeFixture { f in
        let records = try await networkFilterFixtureRecords(f)
        let expected: [String: JSON] = [
            "bridge-running": [
                "bridge": [
                    "NetworkID": "dockair-default", "EndpointID": .string(records["bridge-running"]!.id),
                    "Gateway": "192.168.64.1", "IPAddress": "192.168.64.9", "IPPrefixLen": 24, "MacAddress": .null,
                ]
            ],
            "bridge-stopped": ["bridge": stoppedEndpoint("dockair-default")],
            "legacy": ["bridge": stoppedEndpoint("dockair-default")], "isolated": ["none": stoppedEndpoint("")],
            "frontend": ["frontend": stoppedEndpoint(networkFilterFrontendID)],
            "multi": [
                "frontend": stoppedEndpoint(networkFilterFrontendID),
                "backend": stoppedEndpoint(networkFilterBackendID),
            ],
            "unmanaged": ["apple-net": stoppedEndpoint("apple-net")],
            "missing": ["backend": stoppedEndpoint(networkFilterBackendID)],
        ]
        let rows = try await f.get("/containers/json?all=1").array
        #expect(rows.count == expected.count)
        for row in rows {
            let name = String(row["Names"].array.first?.string.dropFirst() ?? "")
            let networks = row["NetworkSettings"]["Networks"]
            #expect(networks == expected[name], "\(name)")
            let inspected = try await f.get("/containers/\(row["Id"].string)/json")["NetworkSettings"]
            #expect(inspected["Networks"] == networks, "\(name)")
            #expect(inspected["IPAddress"] == (name == "bridge-running" ? "192.168.64.9" : ""), "\(name)")
            // Every projected name and exposed ID selects its record.
            for (key, endpoint) in networks.object {
                for value in [key, endpoint["NetworkID"].string] where !value.isEmpty {
                    let selected = try await f.get(
                        "/containers/json?all=1&filters="
                            + #require(
                                String(decoding: JSON.object(["network": [.string(value)]]).data(), as: UTF8.self)
                                    .addingPercentEncoding(withAllowedCharacters: .alphanumerics)))
                    #expect(selected.array.contains { $0["Id"] == row["Id"] }, "\(name) \(value)")
                }
            }
        }
    }
}
