import Foundation
import Testing

@testable import DockAirCore

@Test func networkListScopeFiltersVisibleRowsOnly() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory)
    let gateway = Gateway(store: store, runtime: runtime)
    for name in ["default", "private-net", "foreign-net"] {
        await runtime.replaceNetwork(name, with: ["id": .string(name)])
    }
    try store.update {
        $0.networks["owned-id"] = ["Name": "private-net", "ID": "owned-id", "Labels": ["team": "test"]]
    }
    func list(_ filters: JSON) async throws -> Response {
        let encoded = String(decoding: try filters.data(), as: UTF8.self).addingPercentEncoding(
            withAllowedCharacters: .alphanumerics)!
        return await gateway.handle(try Request(method: "GET", uri: "/v1.45/networks?filters=" + encoded))
    }
    let both = ["bridge", "private-net"]
    let cases: [(JSON, [String])] = [
        ([:], both), (["scope": []], both), (["scope": ["local": false]], both),
        (["scope": ["local"]], both), (["scope": ["swarm", "local"]], both),
        (["scope": ["swarm"]], []), (["scope": ["LOCAL"]], []), (["scope": ["loc.*"]], []),
        (["scope": [""]], []), (["scope": ["local"], "type": ["builtin"]], ["bridge"]),
        (["scope": ["local": true], "label": ["team=test"], "driver": ["bridge"]], ["private-net"]),
        (["scope": ["swarm"], "name": ["private-net"]], []),
    ]
    for (filters, expected) in cases {
        let response = try await list(filters)
        try #require(response.status == 200)
        let rows = try JSON.decode(response.body).array
        #expect(rows.map { $0["Name"].string }.sorted() == expected)
        #expect(rows.allSatisfy { $0["Scope"] == "local" })
    }
    #expect(try await list(["scope": [1]]).status == 400)
    #expect(try await list(["scope": ["local"], "unsupported-filter": []]).status == 501)
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_NETWORK_LIST"] == "1"))
func nativeNetworkListScopeDockerClient() async throws {
    let runtime = try await NativeRuntime()
    let before = try await runtime.networks().map { $0["id"].string }.sorted()
    try #require(before.contains("default"), "requires the existing native default network")
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(store: try Store(directory: directory + "/store"), runtime: runtime)
    var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    env["DOCKER_CONFIG"] = directory + "/config"
    try privateDirectory(directory + "/config")
    let docker = try ProcessRunner(binary: executablePath("docker"), environment: env)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    do {
        // The private store owns no custom network. Only the native default is visible as bridge.
        let cases: [([String], [String])] = [
            (["scope=local"], ["bridge local"]), (["scope=swarm"], []),
            (["scope=swarm", "scope=local", "type=builtin"], ["bridge local"]),
            (["scope=local", "type=custom"], []),
            (["scope=local", "dangling=false"], ["bridge local"]),
            (["scope=local", "dangling=true"], []),
        ]
        for (filters, expected) in cases {
            let args =
                ["--host", "unix://" + server.socket, "network", "ls", "--format", "{{.Name}} {{.Scope}}"]
                + filters.flatMap { ["--filter", $0] }
            let result = try await docker.run(args, timeout: .seconds(20))
            try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
            #expect(String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init) == expected)
        }
        #expect(try await runtime.networks().map { $0["id"].string }.sorted() == before)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
