import Foundation
import Testing

@testable import DockAirCore

/// While Apple's builder cannot start, Buildx 0.39 silently creates `buildx_buildkit_default`
/// from `moby/buildkit:buildx-stable-1`: privileged, `unless-stopped`, with the volume
/// `buildx_buildkit_default_state` at `/var/lib/buildkit`. DockAir refuses that container
/// and says why; builders created on purpose keep working.
@Test(
    .enabled(if: (try? executablePath("docker")) != nil && (try? executablePath("docker-buildx")) != nil))
func buildxFallbackBuilderIsRefusedWithTheReasonDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.replaceSnapshot("buildkit", with: ["status": ["state": "stopping"]])
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    try privateDirectory(environment["DOCKER_CONFIG"]! + "/cli-plugins")
    try FileManager.default.createSymbolicLink(
        atPath: environment["DOCKER_CONFIG"]! + "/cli-plugins/docker-buildx",
        withDestinationPath: try executablePath("docker-buildx"))
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        let fallback = try await docker.run(
            ["buildx", "inspect", "--bootstrap", "--timeout", "10s"], timeout: .seconds(60))
        let message = String(decoding: fallback.stderr, as: UTF8.self)
        #expect(fallback.code != 0)
        #expect(message.contains("Apple's builder is unavailable (native BuildKit builder is stopping"), "\(message)")
        #expect(message.contains("container builder start"), "\(message)")
        #expect(store.snapshot().containers.isEmpty)
        #expect(store.snapshot().volumes.isEmpty)

        let deliberate = try await docker.run([
            "create", "--name", "buildx_buildkit_mine0", "--privileged", "moby/buildkit:buildx-stable-1",
        ])
        #expect(deliberate.code == 0, "\(String(decoding: deliberate.stderr, as: UTF8.self))")
        let otherImage = try await docker.run(["create", "--name", "buildx_buildkit_default", "alpine:3.22", "true"])
        #expect(otherImage.code == 0, "\(String(decoding: otherImage.stderr, as: UTF8.self))")
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test func buildKitStarterRemembersWhyTheBuilderLastFailed() async throws {
    let runtime = FixtureRuntime()
    let starter = BuildKitStarter()
    await runtime.replaceSnapshot("buildkit", with: ["status": ["state": "stopping"]])
    await #expect(throws: APIError.self) { try await starter.ensure(runtime, create: {}) }
    #expect(await starter.lastFailure?.contains("builder is stopping") == true)
    await runtime.replaceSnapshot("buildkit", with: ["status": ["state": "running"]])
    try await starter.ensure(runtime, create: {})
    #expect(await starter.lastFailure == nil)
}
