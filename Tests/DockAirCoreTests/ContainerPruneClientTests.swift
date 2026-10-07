import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(if: (try? executablePath("node")) != nil && (try? executablePath("docker")) != nil),
    arguments: ["1h", "2000-01-01T00:00:00Z", "946684800"])
func containerPruneDockerClient(cutoff: String) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.requireStoppedForDeletion()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    var ids: [String] = []
    for name in ["prune-client-target", "prune-client-kept", "prune-client-running", "prune-client-recent"] {
        var labels: JSON = ["scope": "prune-client", "disposable": "yes"]
        if name == "prune-client-kept" { labels["protected"] = "" }
        let created = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=" + name,
                body: JSON.object(["Image": "alpine:3.22", "Labels": labels]).data()))
        try #require(created.status == 201)
        let id = try JSON.decode(created.body)["Id"].string
        try store.update {
            $0.containers[id]?.created =
                name == "prune-client-recent"
                ? "9999-12-31T23:59:59Z" : "2000-01-01T00:00:00Z"
        }
        ids.append(id)
    }
    var running = try await runtime.container("prune-client-running")
    running["status"]["state"] = "running"
    await runtime.replaceSnapshot("prune-client-running", with: running)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    do {
        let result = try await ProcessRunner(binary: executablePath("node"), environment: environment).run(
            [root + "/scripts/tests/fixtures/container-prune-client.mjs", server.socket] + ids
                + [try executablePath("docker"), cutoff], timeout: .seconds(15))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("container-prune-client-ok"))
        #expect(Set(store.snapshot().containers.keys) == Set(ids.dropFirst()))
        #expect(await runtime.deleteAttempts == ["prune-client-target"])
        #expect(await runtime.forcedDeletes.isEmpty)
        #expect(await runtime.startCount == 0)
        #expect(try await runtime.container("prune-client-running") == running)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
