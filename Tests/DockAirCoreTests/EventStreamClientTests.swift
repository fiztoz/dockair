import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("bun")) != nil && (try? executablePath("docker")) != nil))
func eventsSinceUntilDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let dockerConfig = directory + "/docker-config"
    try privateDirectory(dockerConfig)
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: FixtureRuntime())
    let base: Int64 = 1_577_836_800  // 2020-01-01T00:00:00Z
    let front: JSON = ["name": "web", "tier": "front", "image": "docker.io/library/alpine:3.22"]
    await gateway.recordEvent("container", "create", "c1", at: base, labels: front)
    await gateway.recordEvent("container", "die", "c1", at: base + 10, labels: front)
    await gateway.recordEvent("network", "create", "n1", at: base + 20, labels: ["name": "fixture-network"])
    await gateway.recordEvent("container", "start", "c1", at: base + 30, labels: front)
    await gateway.recordEvent("container", "health_status: healthy", "c1", at: base + 40, labels: front)
    await gateway.recordEvent("container", "health_status: unhealthy", "c1", at: base + 50, labels: front)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { entry in
        !["DOCKER", "COMPOSE", "BUILDX", "BUILDKIT", "DOCKAIR"].contains { entry.key.hasPrefix($0) }
    }
    environment["DOCKER_CONFIG"] = dockerConfig
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    do {
        let result = try await ProcessRunner(binary: executablePath("bun"), environment: environment).run(
            [
                root + "/scripts/tests/fixtures/events-client.ts", server.socket, try executablePath("docker"),
                String(base),
            ],
            timeout: .seconds(60))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("events-client-ok"))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
