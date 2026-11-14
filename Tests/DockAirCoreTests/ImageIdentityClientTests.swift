import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("bun")) != nil && (try? executablePath("docker")) != nil))
func imageIdentityDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let id = "sha256:" + String(repeating: "a", count: 64)
    let names = [
        "docker.io/library/alpine:one", "docker.io/library/alpine:two",
        "docker.io/library/alpine@sha256:" + String(repeating: "b", count: 64),
    ]
    let runtime = FixtureRuntime()
    await runtime.setImageListSnapshots([])
    for name in names {
        await runtime.addImage([
            "buildReference": .string(name),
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
    var environment = ProcessInfo.processInfo.environment.filter { entry in
        !["DOCKER", "COMPOSE", "BUILDX", "BUILDKIT", "DOCKAIR"].contains { entry.key.hasPrefix($0) }
    }
    environment["DOCKER_CONFIG"] = dockerConfig
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    let bun = try executablePath("bun")
    let docker = try executablePath("docker")
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    do {
        let result = try await ProcessRunner(binary: bun, environment: environment).run(
            [root + "/scripts/tests/fixtures/image-identity-client.ts", server.socket, docker, id] + names,
            timeout: .seconds(20))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("image-identity-client-ok"))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
