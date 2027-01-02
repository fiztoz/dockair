import Foundation
import Testing

@testable import DockAirCore

private struct NetworkUseFixture {
    let store: Store
    let runtime = FixtureRuntime()
    let gateway: Gateway

    init(_ directory: String) throws {
        store = try Store(directory: directory + "/store")
        gateway = Gateway(store: store, runtime: runtime)
    }

    func populate() async throws {
        await runtime.replaceNetwork("default", with: ["id": "default"])
        await runtime.replaceNetwork("foreign", with: ["id": "foreign"])
        let names = ["idle", "configured", "live", "primary", "secondary", "helper", "collision"]
        try store.update { snapshot in
            for name in names {
                let id = "id-" + name
                snapshot.networks[id] = ["ID": .string(id), "Name": .string(name), "Labels": ["team": "sample"]]
            }
            snapshot.containers["work"] = ContainerRecord(
                id: "work", name: "work", runtimeName: "work", created: "2026-01-01T00:00:00Z",
                config: [
                    "HostConfig": ["NetworkMode": "primary"],
                    "NetworkingConfig": ["EndpointsConfig": ["id-secondary": [:]]],
                ],
                platform: "linux/arm64", mounts: [], exitCode: 0)
        }
        for name in names {
            await runtime.replaceNetwork(
                name,
                with: ["id": .string(name), "configuration": ["labels": ["io.dockair.id": .string("id-" + name)]]])
        }
        await runtime.replaceSnapshot(
            "external",
            with: [
                "id": "external", "configuration": ["networks": [["network": "configured"]]],
                "status": ["networks": [["network": "live"]]],
            ])
        for name in ["helper", "collision"] {
            let id = "id-" + name
            let helper = serviceDNSName(id)
            await runtime.replaceSnapshot(
                helper,
                with: [
                    "id": .string(helper),
                    "configuration": [
                        "labels": [
                            "io.dockair.id": .string(id),
                            "io.dockair.service-dns": .string(name == "helper" ? id : "wrong"),
                        ], "networks": [["network": .string(name)]],
                    ],
                ])
        }
    }

    func list(_ filters: JSON) async throws -> Response {
        let encoded = try #require(
            String(decoding: try filters.data(), as: UTF8.self).addingPercentEncoding(
                withAllowedCharacters: .alphanumerics))
        return await gateway.handle(try Request(method: "GET", uri: "/v1.45/networks?filters=" + encoded))
    }
}

@Test func networkListDanglingAccountsForPersistedAndNativeMembership() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let f = try NetworkUseFixture(directory)
    try await f.populate()
    let unused = ["helper", "idle"]
    let busy = ["bridge", "collision", "configured", "live", "primary", "secondary"]
    let all = (unused + busy).sorted()
    let cases: [(JSON, [String], Int)] = [
        ([:], all, 0), (["dangling": []], all, 0), (["dangling": ["1": false]], all, 0),
        (["dangling": ["true", "true"]], unused, 1), (["dangling": ["1": true], "label": ["team=sample"]], unused, 1),
        (["dangling": ["false"]], busy, 1), (["dangling": ["0"], "type": ["builtin"]], ["bridge"], 0),
        (["dangling": ["1"], "type": ["builtin"]], [], 0), (["dangling": ["1"], "scope": ["swarm"]], [], 0),
    ]
    for (filters, expected, calls) in cases {
        let before = await f.runtime.containerListingCalls
        let res = try await f.list(filters)
        try #require(res.status == 200)
        #expect(try JSON.decode(res.body).array.map { $0["Name"].string }.sorted() == expected)
        #expect(await f.runtime.containerListingCalls == before + calls)
    }
    for values in [[""], ["TRUE"], ["true", "1"], ["0", "false"], ["true", "false"]] {
        #expect(try await f.list(["dangling": .strings(values)]).status == 400)
    }
    await f.runtime.replaceNetwork(
        "idle", with: ["id": "idle", "configuration": ["labels": ["io.dockair.id": "replacement"]]])
    #expect(try await f.list(["dangling": ["true"]]).status == 409)
}

@Test func networkListDanglingInventoryFailureDoesNotReturnPartialRows() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let f = try NetworkUseFixture(directory)
    try await f.populate()
    let original = await f.runtime.networkRecords
    let stored = f.store.snapshot().networks
    for failure: FixtureRuntime.InventoryFailure in [.networks, .containers] {
        await f.runtime.failInventory(failure)
        let res = try await f.list(["dangling": ["false"]])
        #expect(res.status == 503)
        #expect(try JSON.decode(res.body)["message"].string.contains("inventory unavailable"))
        #expect(await f.runtime.networkRecords == original)
        #expect(f.store.snapshot().networks == stored)
    }
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func networkListDanglingDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let f = try NetworkUseFixture(directory)
    try await f.populate()
    var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    env["DOCKER_CONFIG"] = directory + "/config"
    try privateDirectory(directory + "/config")
    let docker = try ProcessRunner(binary: executablePath("docker"), environment: env)
    let server = try await GatewayServer.start(gateway: f.gateway, socket: directory + "/docker.sock")
    do {
        for (value, expected) in [
            ("true", ["helper", "idle"]), ("false", ["collision", "configured", "live", "primary", "secondary"]),
        ] {
            let res = try await docker.run(
                [
                    "--host", "unix://" + server.socket, "network", "ls", "--filter", "dangling=" + value, "--filter",
                    "type=custom", "--format", "{{.Name}}",
                ], timeout: .seconds(20))
            try #require(res.code == 0, "\(String(decoding: res.stderr, as: UTF8.self))")
            #expect(
                String(decoding: res.stdout, as: UTF8.self).split(separator: "\n").map(String.init).sorted() == expected
            )
        }
        // Desktop needs an exact ID for unused networks, not the live endpoint count from inspect.
        let reserved = String(repeating: "a", count: 64)
        try f.store.update { snapshot in
            snapshot.networks[reserved] = ["ID": .string(reserved), "Name": "reserved"]
        }
        await f.runtime.replaceNetwork(
            "reserved", with: ["id": "reserved", "configuration": ["labels": ["io.dockair.id": .string(reserved)]]])
        func unused(_ id: String) async throws -> Data {
            let result = try await docker.run(
                [
                    "--host", "unix://" + server.socket, "network", "ls", "--no-trunc", "--filter", "id=" + id,
                    "--filter", "dangling=true", "--format", "{{.ID}}",
                ], timeout: .seconds(20))
            try #require(result.code == 0)
            return result.stdout
        }
        #expect(try await unused(reserved) == Data((reserved + "\n").utf8))
        try f.store.update { snapshot in
            snapshot.containers["new"] = ContainerRecord(
                id: "new", name: "new", runtimeName: "new", created: "2026-01-01T00:00:00Z",
                config: ["NetworkingConfig": ["EndpointsConfig": ["reserved": [:]]]],
                platform: "linux/arm64", mounts: [])
        }
        for id in [reserved, "id-secondary", "id-configured"] {
            #expect(try await unused(id).isEmpty)
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
