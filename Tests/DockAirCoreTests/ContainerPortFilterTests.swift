import Foundation
import Testing

@testable import DockAirCore

private func portFilterURI(_ filters: JSON, options: String = "all=1") throws -> String {
    let encoded = try #require(
        String(decoding: filters.data(), as: UTF8.self).addingPercentEncoding(withAllowedCharacters: .alphanumerics))
    return "/containers/json?" + options + "&filters=" + encoded
}

/// Static port configurations need no host sockets, allocation or create cycles.
func portFilterFixtureRecords(_ fixture: ContainerSizeFixture) async throws -> [String: ContainerRecord] {
    let specs: [(String, JSON, JSON)] = [
        ("web", ["80/tcp": [["HostIp": "0.0.0.0", "HostPort": "8080"]]], ["80/tcp": [:]]),
        ("dns", ["53/udp": [["HostIp": "0.0.0.0", "HostPort": "5353"]], "53/tcp": [["HostPort": "5354"]]], .null),
        ("exposed", .null, ["9000/tcp": [:]]),
        (
            "multi",
            [
                "3000/tcp": [["HostIp": "127.0.0.1", "HostPort": "3000"], ["HostIp": "0.0.0.0", "HostPort": "3001"]]
            ],
            ["9229/tcp": [:]]
        ),
        ("plain", .null, .null), ("missing", ["80/tcp": [["HostPort": "8081"]]], .null),
    ]
    var records: [String: ContainerRecord] = [:]
    for (index, spec) in specs.enumerated() {
        let (name, bindings, exposed) = spec
        var config: JSON = [
            "Image": "alpine:3.22", "HostConfig": ["NetworkMode": "bridge"],
            "Labels": ["group": .string(["dns", "multi"].contains(name) ? "chosen" : "other")],
        ]
        if bindings != .null { config["HostConfig"]["PortBindings"] = bindings }
        if exposed != .null { config["ExposedPorts"] = exposed }
        let record = ContainerRecord(
            id: newID(), name: name, runtimeName: name, created: String(format: "2026-01-01T00:00:%02dZ", index),
            config: config, platform: "linux/arm64", mounts: [])
        let running = name == "web"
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

@Test func containerPortFiltersParseMobyGrammarAsBoundedSelectors() throws {
    let filter = try ContainerPortFilter([
        "publish": ["80", "80/", "53/udp", "080", "0", "1-65535/sctp", "443-443/TCP"], "expose": ["9000-9229"],
    ])
    #expect(filter.publish.map(\.proto) == ["tcp", "tcp", "udp", "tcp", "tcp", "sctp", "TCP"])
    #expect(filter.publish.map(\.ports) == [80...80, 80...80, 53...53, 80...80, 0...0, 1...65535, 443...443])
    #expect(filter.expose.map(\.ports) == [9000...9229])
    #expect(try ContainerPortFilter([:]).publish.isEmpty)
    for value in [
        "", "/tcp", "80:80", "127.0.0.1:80", "80/tcp/udp", "1-2-3", "-80", "80-", "90-80", "65536", "1-65536",
        "+80", " 80", "80 ", "0x50", "８０", "eighty", "80/tcp:",
    ] {
        for key in ["publish", "expose"] {
            #expect(throws: APIError.self, "\(key)=\(value)") { try ContainerPortFilter([key: [value]]) }
        }
    }
}

@Test func containerPortFiltersMatchPublishedHostAndExposedContainerPorts() async throws {
    try await withContainerSizeFixture { f in
        let records = try await portFilterFixtureRecords(f)
        for (key, value, names) in [
            ("publish", "8080", ["web"]), ("publish", "8080/tcp", ["web"]), ("publish", "8080/", ["web"]),
            ("publish", "08080", ["web"]), ("publish", "8080/udp", []), ("publish", "8080/TCP", []),
            ("publish", "80", []), ("publish", "8081", ["missing"]), ("publish", "8080-8081", ["missing", "web"]),
            ("publish", "5353/udp", ["dns"]), ("publish", "5353", []), ("publish", "5354", ["dns"]),
            ("publish", "3001", ["multi"]), ("publish", "3000-3001", ["multi"]), ("publish", "9000", []),
            ("publish", "0", []), ("publish", "0-9999", ["missing", "multi", "dns", "web"]),
            ("expose", "80", ["missing", "web"]), ("expose", "80/tcp", ["missing", "web"]),
            ("expose", "53/udp", ["dns"]), ("expose", "53", ["dns"]), ("expose", "9000", ["exposed"]),
            ("expose", "9229", ["multi"]), ("expose", "3000", ["multi"]), ("expose", "8080", []),
            ("expose", "1-1024", ["missing", "dns", "web"]), ("expose", "9000-9229/udp", []), ("expose", "0", []),
        ] {
            let rows = try await f.get(portFilterURI([key: [.string(value)]])).array
            #expect(rows.map { $0["Id"].string } == names.map { records[$0]!.id }, "\(key)=\(value)")
        }
        #expect(await f.runtime.containerSizeQueries.isEmpty)
    }
}

@Test func containerPortFiltersOrValuesAndGroupsThenAndOtherFilters() async throws {
    try await withContainerSizeFixture { f in
        let records = try await portFilterFixtureRecords(f)
        for filters in [
            JSON.object(["publish": ["8080", "3001", "8080"]]), ["publish": ["8080": true, "3001": true, "9": false]],
        ] {
            let rows = try await f.get(portFilterURI(filters)).array
            #expect(rows.map { $0["Id"].string } == ["multi", "web"].map { records[$0]!.id })
        }
        // Moby checks both port groups in one pass, unlike other filter groups.
        let either = try await f.get(portFilterURI(["publish": ["5353/udp"], "expose": ["9000"]])).array
        #expect(either.map { $0["Id"].string } == ["exposed", "dns"].map { records[$0]!.id })
        let labeled = try await f.get(
            portFilterURI(["publish": ["5353/udp"], "expose": ["9000"], "label": ["group=chosen"]])
        ).array
        #expect(labeled.map { $0["Id"].string } == [records["dns"]!.id])
        for filters in [
            JSON.object(["publish": ["8080"]]), ["publish": []], ["expose": [:]], ["expose": ["9000": false]],
        ] {
            let rows = try await f.get(portFilterURI(filters, options: "")).array
            #expect(rows.map { $0["Id"].string } == [records["web"]!.id])
        }
        #expect(try await f.get(portFilterURI(["expose": ["9000"]], options: "")).array.isEmpty)
        let created = try await f.get(portFilterURI(["expose": ["9000"], "status": ["created"]], options: "")).array
        #expect(created.map { $0["Id"].string } == [records["exposed"]!.id])
        let limited = try await f.get(portFilterURI(["expose": ["80"]], options: "limit=1")).array
        #expect(limited.map { $0["Id"].string } == [records["missing"]!.id])
    }
}

@Test func containerPortFiltersComposeWithBoundsLimitSizeAndMissingNative() async throws {
    try await withContainerSizeFixture { f in
        let records = try await portFilterFixtureRecords(f)
        let filters: JSON = [
            "publish": ["5353/udp", "3000"], "before": ["missing"], "since": ["dns"], "label": ["group=chosen"],
        ]
        let rows = try await f.get("/v1.41" + portFilterURI(filters, options: "limit=1&size=1")).array
        #expect(rows.map { $0["Id"].string } == [records["multi"]!.id])
        #expect(rows.first?["SizeRw"] == 4000)
        #expect(await f.runtime.containerSizeQueries == [records["multi"]!.runtimeName])
        let missing = try await f.get(
            "/v1.45" + portFilterURI(["publish": ["8081"], "status": ["dead"]], options: "")
        ).array
        #expect(missing.map { $0["Id"].string } == [records["missing"]!.id])
    }
}

@Test func containerPortFiltersRejectInvalidValuesBeforeNativeReads() async throws {
    try await withContainerSizeFixture { f in
        let reads = await f.runtime.containerListingCalls
        for filters in [
            JSON.object(["publish": ["80:80"]]), ["expose": ["90-80"]], ["publish": ["80/tcp/udp"]],
            ["expose": ["65536"]], ["publish": [""]], ["publish": ["80": true, "1-2-3": true]], ["publish": "80"],
            ["expose": [80]], ["expose": ["80": "true"]], ["publish": .null],
        ] {
            let response = await f.gateway.handle(
                try Request(method: "GET", uri: portFilterURI(filters, options: "limit=1&size=1")))
            #expect(response.status == 400, "\(filters)")
        }
        #expect(await f.runtime.containerListingCalls == reads)
        #expect(await f.runtime.containerSizeQueries.isEmpty)
    }
}
