import Foundation
import Testing

@testable import DockAirCore

/// A BuildKit build with two tags exports one descriptor per tag; on a cached
/// base image a single native load of that index failed with Apple's `516`
/// "item with the same name already exists".
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILD"] == "1"))
func nativeDockerBuildWithSeveralTags() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_BUILDKIT"] = "1"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    // Keep the isolated config while retaining Homebrew's Buildx plugin.
    let buildx = try executablePath("docker-buildx")
    try privateDirectory(environment["DOCKER_CONFIG"]! + "/cli-plugins")
    try FileManager.default.createSymbolicLink(
        atPath: environment["DOCKER_CONFIG"]! + "/cli-plugins/docker-buildx", withDestinationPath: buildx)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let token = "dockair-tags-" + newID().prefix(12)
    let tags = [token + ":a", token + ":b"]
    let context = directory + "/context"
    try privateDirectory(context)
    try Data("FROM alpine:3.22\nRUN echo \(token) > /proof\n".utf8)
        .write(to: URL(fileURLWithPath: context + "/Dockerfile"))
    func cleanup() async {
        _ = try? await docker.run(["rmi"] + tags, timeout: .seconds(60))
        await server.stop()
    }
    do {
        try await ensureNativeImage(runtime, "alpine:3.22")
        let built = try await docker.run(
            ["build", "--progress", "plain", "-t", tags[0], "-t", tags[1], context], timeout: .seconds(300))
        try #require(built.code == 0, "\(String(decoding: built.stderr, as: UTF8.self))")
        let ids = try await docker.run(["image", "inspect", "--format", "{{.Id}}"] + tags, timeout: .seconds(30))
        try #require(ids.code == 0, "\(String(decoding: ids.stderr, as: UTF8.self))")
        let lines = String(decoding: ids.stdout, as: UTF8.self).split(separator: "\n")
        #expect(lines.count == 2 && lines[0] == lines[1], "\(lines)")
        let proof = try await docker.run(
            ["run", "--rm", "--network", "none", tags[1], "cat", "/proof"], timeout: .seconds(120))
        #expect(proof.code == 0, "\(String(decoding: proof.stderr, as: UTF8.self))")
        #expect(String(decoding: proof.stdout, as: UTF8.self) == token + "\n")
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}
