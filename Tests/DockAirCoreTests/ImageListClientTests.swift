import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("bun")) != nil && (try? executablePath("docker")) != nil))
func imageListDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let id = "sha256:" + String(repeating: "a", count: 64)
    let digest = "sha256:" + String(repeating: "b", count: 64)
    let names = ["docker.io/library/alpine:one", "docker.io/library/alpine:two", "docker.io/library/alpine@" + digest]
    let runtime = FixtureRuntime()
    await runtime.setImageListSnapshots([])
    for name in names {
        await runtime.addImage([
            "configuration": [
                "name": .string(name), "creationDate": "2026-09-08T00:00:00Z", "descriptor": ["digest": .string(id)],
            ],
            "variants": [
                [
                    "platform": ["os": "linux", "architecture": "arm64"], "size": 1024,
                    "config": ["config": [:], "rootfs": ["type": "layers", "diff_ids": []]],
                ]
            ],
        ])
    }
    let dockerConfig = directory + "/docker-config"
    try privateDirectory(dockerConfig)
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { entry in
        !["DOCKER", "COMPOSE", "BUILDX", "BUILDKIT", "DOCKAIR"].contains { entry.key.hasPrefix($0) }
    }
    environment["DOCKER_CONFIG"] = dockerConfig
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    do {
        let result = try await ProcessRunner(binary: executablePath("bun"), environment: environment).run(
            [root + "/scripts/tests/fixtures/image-list-client.ts", server.socket, try executablePath("docker"), id]
                + names,
            timeout: .seconds(20))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("image-list-client-ok"))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
