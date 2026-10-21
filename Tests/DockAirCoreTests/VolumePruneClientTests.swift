import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("node")) != nil && (try? executablePath("docker")) != nil))
func volumePruneDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    for (name, labels) in [
        ("volume-prune-client-target", ["scope": "volume-prune-client"]),
        ("volume-prune-client-protected", ["scope": "volume-prune-client", "protected": ""]),
        ("volume-prune-client-other", ["scope": "elsewhere"]),
        ("volume-prune-client-used", ["scope": "volume-prune-client"]),
    ] {
        let created = await gateway.handle(
            try Request(
                method: "POST", uri: "/volumes/create",
                body: JSON.object(["Name": .string(name), "Labels": .object(labels.mapValues { .string($0) })]).data()))
        try #require(created.status == 201)
    }
    func container(_ name: String, config: JSON) async throws -> (id: String, anonymous: String?) {
        var config = config
        config["Image"] = "alpine:3.22"
        let created = await gateway.handle(
            try Request(method: "POST", uri: "/containers/create?name=" + name, body: config.data()))
        try #require(created.status == 201)
        let id = try JSON.decode(created.body)["Id"].string
        return (id, try store.container(id).mounts.first(where: { $0.anonymous })?.name)
    }
    let owner = try await container("volume-prune-client-owner", config: ["Volumes": ["/anonymous": [:]]])
    let orphan = try #require(owner.anonymous)
    let removed = await gateway.handle(try Request(method: "DELETE", uri: "/containers/" + owner.id))
    try #require(removed.status == 204)
    let keeper = try await container(
        "volume-prune-client-keeper",
        config: [
            "Volumes": ["/anonymous": [:]],
            "HostConfig": ["Binds": ["volume-prune-client-used:/used"]],
        ])
    let usedAnonymous = try #require(keeper.anonymous)
    try #require(store.snapshot().volumes[orphan] != nil)

    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    do {
        let result = try await ProcessRunner(binary: executablePath("node"), environment: environment).run(
            [
                root + "/scripts/tests/fixtures/volume-prune-client.mjs", server.socket, orphan, usedAnonymous,
                "volume-prune-client-target", "volume-prune-client-protected", "volume-prune-client-other",
                "volume-prune-client-used", try executablePath("docker"),
            ], timeout: .seconds(20))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("volume-prune-client-ok"))
        #expect(
            Set(store.snapshot().volumes.keys) == [
                usedAnonymous, "volume-prune-client-protected", "volume-prune-client-other",
                "volume-prune-client-used",
            ])
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
