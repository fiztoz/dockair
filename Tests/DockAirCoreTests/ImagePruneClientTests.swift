import Foundation
import Testing

@testable import DockAirCore

private func storeImage(
    _ name: String, digest: String, created: String? = "2001-01-01T00:00:00Z", labels: JSON = [:]
) -> JSON {
    var config: JSON = ["config": ["Labels": labels], "rootfs": ["type": "layers", "diff_ids": []]]
    if let created { config["created"] = .string(created) }
    return [
        "configuration": [
            "name": .string(name), "creationDate": "2026-09-08T00:00:00Z", "descriptor": ["digest": .string(digest)],
        ],
        "variants": [["platform": ["os": "linux", "architecture": "arm64"], "size": 10, "config": config]],
    ]
}

/// A native container from Apple's CLI that DockAir does not manage.
private func nativeUser(_ name: String, reference: String = "", digest: String = "") -> JSON {
    [
        "id": .string(name), "status": ["state": "stopped", "networks": []],
        "configuration": [
            "labels": [:],
            "image": ["reference": .string(reference), "descriptor": ["digest": .string(digest)]],
        ],
    ]
}

@Test(.enabled(if: (try? executablePath("node")) != nil && (try? executablePath("docker")) != nil))
func imagePruneDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    func digest(_ character: Character) -> String { "sha256:" + String(repeating: character, count: 64) }
    let scope: JSON = ["scope": "image-prune-client"]
    let protectedLabels: JSON = ["scope": "image-prune-client", "protected": ""]
    let dangling = digest("d")
    let redis = "docker.io/library/redis@" + digest("e")
    let alpine = "docker.io/library/alpine:3.22"
    let names = [
        dangling, redis, "example.com/target:1", "example.com/protected:1", "example.com/recent:1",
        "ghcr.io/apple/containerization/vminit:0.47.0", "example.com/used:1", alpine,
    ]
    for image in [
        storeImage(dangling, digest: dangling),
        storeImage(redis, digest: digest("e")),
        storeImage(names[2], digest: digest("1"), created: "2000-01-01T00:00:00Z", labels: scope),
        storeImage(names[3], digest: digest("2"), created: "2000-01-01T00:00:00Z", labels: protectedLabels),
        storeImage(names[4], digest: digest("3"), created: "9999-12-31T23:59:59Z", labels: scope),
        storeImage(names[5], digest: digest("4"), created: "2000-01-01T00:00:00Z", labels: scope),
        storeImage(names[6], digest: digest("5"), created: "2000-01-01T00:00:00Z", labels: scope),
    ] { await runtime.addImage(image) }
    // The fixture image is in use by one native container; another uses a tag.
    await runtime.replaceSnapshot(
        "image-prune-client-digest", with: nativeUser("image-prune-client-digest", digest: "sha256:fixture"))
    await runtime.replaceSnapshot(
        "image-prune-client-tag", with: nativeUser("image-prune-client-tag", reference: names[6]))
    await runtime.setGarbageBytes(4096)

    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    do {
        let result = try await ProcessRunner(binary: executablePath("node"), environment: environment).run(
            [root + "/scripts/tests/fixtures/image-prune-client.mjs", server.socket] + names + [
                try executablePath("docker")
            ], timeout: .seconds(20))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("image-prune-client-ok"))
        let remaining = await runtime.listedImages.map(imageStoreReference)
        #expect(remaining == [alpine] + names[3...6])
        #expect(await runtime.untagged == [dangling, redis, names[2]])
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
