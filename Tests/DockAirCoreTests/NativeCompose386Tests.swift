import CryptoKit
import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_386_FIXTURE"] != nil))
func nativeComposeBuildsTheUpstream386ArtifactOnARM64() async throws {
    let env = ProcessInfo.processInfo.environment
    let fixture = try #require(env["DOCKAIR_TEST_COMPOSE_386_FIXTURE"])
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary = env["DOCKAIR_TEST_BINARY"] ?? repo.appendingPathComponent("bin/dockair").path
    let runtime = try await NativeRuntime()
    let baseline = try await capturePhase2Profile(runtime)
    let builder = try #require(baseline.containers["buildkit"])
    let tag = try runtime.normalizeImageReference("build-test-platform:test")
    try #require(!baseline.images.contains(where: { $0.hasPrefix(tag + "|") }), "Upstream fixture tag is in use")
    let directory = try temporaryDirectory()
    let context = directory + "/context"
    let yaml = "compose-service-platform-and-no-build-platforms.yaml"
    try privateDirectory(context)
    for (name, sha) in [
        (yaml, "d8f76f7257aeb0daac0e6bb3b0ff9f2ab8d915455c41fd311a9d1bcaed343c22"),
        ("Dockerfile", "e113d796ad1adcbb0b2ec67a0978c227a00f0aa1fa2983014a9af8a9666def71"),
    ] {
        let bytes = try Data(contentsOf: URL(fileURLWithPath: fixture + "/" + name))
        try #require(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == sha)
        try bytes.write(to: URL(fileURLWithPath: context + "/" + name))
    }
    let config = directory + "/client"
    try privateDirectory(config + "/cli-plugins")
    for plugin in ["docker-compose", "docker-buildx"] {
        try FileManager.default.createSymbolicLink(
            atPath: config + "/cli-plugins/" + plugin, withDestinationPath: try executablePath(plugin))
    }
    var clean = env.filter { key, _ in
        !["DOCKER_", "DOCKAIR_", "COMPOSE_", "BUILDKIT_", "BUILDX_"].contains(where: key.hasPrefix)
    }
    clean["DOCKER_CONFIG"] = config
    clean["BUILDKIT_PROGRESS"] = "plain"
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    clean["DOCKER_HOST"] = "unix://" + server.socket
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: clean)
    let cli = ProcessRunner(binary: binary, environment: clean)
    let args = ["compose", "--socket", server.socket, "-p", "cross-" + newID().prefix(12), "-f", context + "/" + yaml]
    let archive = directory + "/export.tar"
    var verifiedRoot: String?

    func verifySavedImage() async throws -> String {
        let root = try await runtime.image(tag)["configuration"]["descriptor"]["digest"].string
        _ = try await docker.checked(["image", "save", "--output", archive, tag], timeout: .seconds(120))
        let report = try await ProcessRunner(binary: try executablePath("python3")).checked([
            repo.appendingPathComponent("scripts/verify-compose-386-image.py").path, archive, root,
        ])
        print(String(decoding: report, as: UTF8.self))
        return root
    }
    func cleanup() async throws {
        // This private Store and socket belong only to this fixture, including any partial negative-control create.
        for id in store.snapshot().containers.keys {
            _ = try await docker.checked(["container", "rm", "-f", "-v", id])
        }
        for name in store.snapshot().networks.keys {
            _ = try await docker.checked(["network", "rm", name])
        }
        if try await runtime.imageReferenceNames().contains(tag) {
            // A late build failure may still have published its image. Verify its contents before removing the tag.
            let root: String
            if let verifiedRoot { root = verifiedRoot } else { root = try await verifySavedImage() }
            try #require(try await runtime.image(tag)["configuration"]["descriptor"]["digest"].string == root)
            try await runtime.untagImage(tag)
        }
        if builder == "stopped", try await runtime.container("buildkit")["status"]["state"].string == "running" {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
        try #require(try await capturePhase2Profile(runtime) == baseline)
    }
    do {
        _ = try await cli.checked(args + ["build"], timeout: .seconds(600))
        let root = try await verifySavedImage()
        verifiedRoot = root
        let summary = try await docker.checked([
            "image", "inspect", "--format", "{{.Os}}/{{.Architecture}} {{.Id}}", tag,
        ])
        try #require(String(decoding: summary, as: UTF8.self) == "linux/386 " + root + "\n")
        let listed = try await docker.checked(["image", "ls", "--no-trunc", "--quiet", "build-test-platform:test"])
        try #require(String(decoding: listed, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == root)
        let history = try await docker.checked(["image", "history", "--format", "{{.CreatedBy}}", tag])
        try #require(String(decoding: history, as: UTF8.self).contains("/log"))
        let up = try await cli.run(args + ["up", "--no-build", "-d"])
        try #require(up.code != 0 && String(decoding: up.stderr, as: UTF8.self).contains("platform linux/386"))
        let create = try await docker.run(["create", "--pull=never", tag, "/bin/true"])
        try #require(
            create.code != 0
                && String(decoding: create.stderr, as: UTF8.self).contains("platform linux/386 (32-bit x86)"))
        try #require(store.snapshot().containers.isEmpty && store.snapshot().networks.isEmpty)
    } catch {
        do { try await cleanup() } catch { Issue.record("386 fixture cleanup failed: \(error)") }
        await server.stop()
        print("Retained 386 fixture at " + directory)
        throw error
    }
    do {
        try await cleanup()
    } catch {
        await server.stop()
        throw error
    }
    await server.stop()
    try FileManager.default.removeItem(atPath: directory)
}
