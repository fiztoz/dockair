import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILD"] == "1"))
func nativeBuildKitSessions() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let server = try await BuildKitServer.start(runtime: runtime, socket: directory + "/buildkit.sock")
    var environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("BUILDX_") && $0.key != "BUILDKIT_HOST"
    }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    // Homebrew installs Buildx through cliPluginsExtraDirs in the user's config.
    // Keep credentials and builder selection isolated while retaining that binary.
    if let buildx = try? executablePath("docker-buildx") {
        let plugins = environment["DOCKER_CONFIG"]! + "/cli-plugins"
        try privateDirectory(plugins)
        try FileManager.default.createSymbolicLink(atPath: plugins + "/docker-buildx", withDestinationPath: buildx)
    }
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let builder = "dockair-session-" + newID().prefix(10)
    let imageTag = String(builder) + ":verification"
    @Sendable func call(_ arguments: [String]) async throws -> String {
        FileHandle.standardError.write(Data("Checking docker \(arguments.joined(separator: " "))\n".utf8))
        let result = try await docker.run(arguments, timeout: .seconds(240))
        guard result.code == 0 else {
            throw APIError(
                500, "Buildx failed (\(result.code)): \(String(decoding: result.stdout + result.stderr, as: UTF8.self))"
            )
        }
        return String(decoding: result.stdout + result.stderr, as: UTF8.self)
    }
    do {
        _ = try await call([
            "buildx", "create", "--name", String(builder), "--driver", "remote", "unix://" + server.socket,
        ])
        let info = try await call(["buildx", "inspect", String(builder), "--bootstrap"])
        #expect(info.contains("running"))
        let context = directory + "/context"
        try privateDirectory(context)
        try Data("session-context".utf8).write(to: URL(fileURLWithPath: context + "/input"))
        let secret = directory + "/secret"
        try Data("session-secret".utf8).write(to: URL(fileURLWithPath: secret))
        try Data(
            """
            FROM alpine:3.22 AS build
            COPY input /input
            RUN --mount=type=secret,id=proof,required=true \
                test "$(cat /run/secrets/proof)" = session-secret && cp /input /result
            FROM scratch
            COPY --from=build /result /result
            """.utf8
        ).write(to: URL(fileURLWithPath: context + "/Dockerfile"))
        let output = directory + "/output"
        _ = try await call([
            "buildx", "build", "--builder", String(builder), "--progress", "plain", "--no-cache",
            "--secret", "id=proof,src=" + secret, "--output", "type=local,dest=" + output, context,
        ])
        #expect(try String(contentsOfFile: output + "/result", encoding: .utf8) == "session-context")
        #expect(try FileManager.default.contentsOfDirectory(atPath: output) == ["result"])
        // OCI output exercises the session's streamed file exporter without a Docker daemon.
        let image = directory + "/image.tar"
        _ = try await call([
            "buildx", "build", "--builder", String(builder), "--progress", "plain",
            "--secret", "id=proof,src=" + secret, "--provenance=false",
            "--output", "type=oci,dest=" + image, "--tag", imageTag, context,
        ])
        let members = try await ProcessRunner(binary: "/usr/bin/tar").checked(["-tf", image])
        #expect(String(decoding: members, as: UTF8.self).contains("index.json"))
        #expect(String(decoding: members, as: UTF8.self).contains("oci-layout"))
        let native = ProcessRunner(binary: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"]!)
        _ = try await native.checked(["image", "load", "--input", image], timeout: .seconds(60))
        #expect(try await runtime.image(imageTag)["configuration"]["name"].string.hasSuffix(imageTag))
        try await runtime.deleteImage(imageTag)
        _ = try await call(["buildx", "rm", String(builder)])
        await server.stop()
        #expect(try await runtime.container("buildkit")["status"]["state"].string == "running")
    } catch {
        try? await runtime.deleteImage(imageTag)
        _ = try? await docker.run(["buildx", "rm", String(builder)], timeout: .seconds(10))
        await server.stop()
        throw error
    }
}
