import Foundation
import Testing

@testable import DockAirCore

private func clientImage(_ name: String, digest: String) -> JSON {
    [
        "configuration": [
            "name": .string(name), "creationDate": "2026-09-08T00:00:00Z", "descriptor": ["digest": .string(digest)],
        ],
        "variants": [
            [
                "platform": ["os": "linux", "architecture": "arm64"], "size": 1,
                "config": ["config": [:], "rootfs": ["type": "layers", "diff_ids": []]],
            ]
        ],
    ]
}

@Test(.enabled(if: (try? executablePath("node")) != nil && (try? executablePath("docker")) != nil))
func diskUsageDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    await runtime.addImage(clientImage("docker.io/library/redis:8", digest: "sha256:redis"))
    await runtime.addImage(clientImage("docker.io/library/redis:latest", digest: "sha256:redis"))
    await runtime.addImage(clientImage("example.com/solo:1", digest: "sha256:solo"))
    await runtime.setDiskBlobs("sha256:fixture", ["base": 100, "alpine": 50])
    await runtime.setDiskBlobs("sha256:redis", ["base": 100, "redis": 30])
    await runtime.setDiskBlobs("sha256:solo", ["solo": 20])
    await runtime.setOrphanBytes(5)

    let name = "disk-usage-client-user"
    let created = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=" + name,
            body: JSON.object(["Image": "alpine:3.22", "HostConfig": ["Binds": ["dfdata:/data"]]]).data()))
    try #require(created.status == 201)
    let spare = await gateway.handle(
        try Request(method: "POST", uri: "/volumes/create", body: JSON.object(["Name": "dfspare"]).data()))
    try #require(spare.status == 201)
    let record = try store.container(name)
    await runtime.setContainerSize(record.runtimeName, 4096)
    var native = try await runtime.container(record.runtimeName)
    native["status"]["state"] = "running"
    await runtime.replaceSnapshot(record.runtimeName, with: native)

    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    do {
        let result = try await ProcessRunner(binary: executablePath("node"), environment: environment).run(
            [root + "/scripts/tests/fixtures/disk-usage-client.mjs", server.socket, try executablePath("docker")],
            timeout: .seconds(60))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("disk-usage-client-ok"))
        await gateway.closeStreams()
        await server.stop()
    } catch {
        await gateway.closeStreams()
        await server.stop()
        throw error
    }
}
