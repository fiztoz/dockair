import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("node")) != nil && (try? executablePath("docker")) != nil))
func networkPruneDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let names = [
        "target", "protected", "other", "used", "recent",
    ].map { "network-prune-client-" + $0 }
    let labels: [String: [String: String]] = [
        names[0]: ["scope": "network-prune-client"],
        names[1]: ["scope": "network-prune-client", "protected": ""],
        names[2]: ["scope": "elsewhere"],
        names[3]: ["scope": "network-prune-client"],
        names[4]: ["scope": "network-prune-client"],
    ]
    var ids: [String: String] = [:]
    for name in names {
        let created = await gateway.handle(
            try Request(
                method: "POST", uri: "/networks/create",
                body: JSON.object([
                    "Name": .string(name), "Labels": .object(labels[name]!.mapValues { .string($0) }),
                ]).data()))
        try #require(created.status == 201)
        ids[name] = try JSON.decode(created.body)["Id"].string
    }
    let container = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=network-prune-client-user",
            body: JSON.object([
                "Image": "alpine:3.22", "HostConfig": ["NetworkMode": .string(names[3])],
            ]).data()))
    try #require(container.status == 201)
    try store.update {
        for name in names {
            $0.networks[ids[name]!]?["Created"] =
                name == names[4] ? "9999-12-31T23:59:59Z" : "2000-01-01T00:00:00Z"
        }
    }

    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    do {
        let result = try await ProcessRunner(binary: executablePath("node"), environment: environment).run(
            [root + "/scripts/tests/fixtures/network-prune-client.mjs", server.socket] + names + [
                try executablePath("docker")
            ], timeout: .seconds(20))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("network-prune-client-ok"))
        #expect(Set(store.snapshot().networks.values.map { $0["Name"].string }) == [names[3], names[4]])
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
