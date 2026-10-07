import Foundation
import Testing

@testable import DockAirCore

/// Real Docker CLI and HTTP framing, with a fixture runtime (no native VM).
@Test(.enabled(if: (try? executablePath("node")) != nil && (try? executablePath("docker")) != nil))
func detachedExecDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.probe(code: 23, output: Data(repeating: 0xAB, count: 1024 * 1024), delay: .seconds(1))
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let created = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=detached-client",
            body: JSON.object(["Image": "alpine:3.22"]).data()))
    #expect(created.status == 201)
    let started = await gateway.handle(try Request(method: "POST", uri: "/containers/detached-client/start"))
    #expect(started.status == 204)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    do {
        let result = try await ProcessRunner(binary: executablePath("node"), environment: environment).run(
            [
                root + "/scripts/tests/fixtures/detached-exec-client.mjs", server.socket, "detached-client",
                try executablePath("docker"),
            ], timeout: .seconds(15))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("detached-exec-client-ok"))
        #expect(await runtime.startedExecutions == 2)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
