import Foundation
import Testing

@testable import DockAirCore

/// docker-java (Testcontainers for Java) reads a classic build's image ID only from Moby's
/// `Successfully built` line, or from a `sha256:` stream line after a quiet build.
@Test(.enabled(if: (try? executablePath("docker")) != nil))
func classicBuildFinalStatusDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let container = directory + "/container"
    try "#!/bin/sh\necho '#1 building with apple'\n".write(toFile: container, atomically: true, encoding: .utf8)
    chmod(container, 0o700)
    let runtime = FixtureRuntime()
    let gateway = Gateway(
        store: try Store(directory: directory + "/state"), runtime: runtime, containerBinary: container)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_BUILDKIT"] = "0"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    func output(_ arguments: [String]) async throws -> String {
        let result = try await docker.run(arguments)
        try #require(result.code == 0, "\(arguments): \(String(decoding: result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self)
    }
    do {
        var image = await runtime.image("alpine:3.22")
        image["configuration"]["descriptor"]["digest"] = .string("sha256:" + String(repeating: "ab", count: 32))
        await runtime.setImageLookupOverrides(["localhost/testcontainers/proof": image, "proof:v2": image])
        let context = directory + "/context"
        try FileManager.default.createDirectory(atPath: context, withIntermediateDirectories: true)
        try "FROM alpine:3.22\n".write(toFile: context + "/Dockerfile", atomically: true, encoding: .utf8)
        let built = try await output(["build", "-t", "localhost/testcontainers/proof", "-t", "proof:v1", context])
        let id = try #require(built.firstMatch(of: /Successfully built ([0-9a-f]{12})\n/)?.1)
        #expect(built.contains("Successfully tagged localhost/testcontainers/proof:latest\n"))
        #expect(built.contains("Successfully tagged proof:v1\n"))
        let quiet = try await output(["build", "-q", "-t", "proof:v2", context])
        #expect(quiet.hasPrefix("sha256:" + id) && !quiet.contains("building with apple"), "\(quiet)")

        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
