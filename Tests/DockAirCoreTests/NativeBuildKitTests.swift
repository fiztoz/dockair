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
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let dockerServer = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let docker = try isolatedBuildxClient(directory: directory, socket: dockerServer.socket)
    let builder = "dockair-session-" + newID().prefix(10)
    let imageTag = String(builder) + ":verification"
    let automaticBuilder = String(builder) + "-auto"
    let loadTag = String(builder) + ":load"
    let automaticTag = String(builder) + ":automatic"
    let driverTag = String(builder) + ":docker-driver"
    let driverLoadTag = String(builder) + ":docker-load"
    let localBaseName = String(builder) + "-base"
    let localBaseTag = localBaseName + ":latest"
    let derivedTag = String(builder) + ":derived"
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
    @Sendable func removeProofContainer() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while true {
            do {
                _ = try await call(["rm", String(builder)])
                return
            } catch let error as APIError {
                // Process exit precedes VM teardown. The API deliberately
                // returns a retryable error after its five-second budget.
                guard error.description.contains("native VM teardown is still in progress; retry removal"),
                    ContinuousClock.now < deadline
                else { throw error }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
    }
    @Sendable func cleanup() async {
        await dockerServer.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
        for tag in [imageTag, loadTag, automaticTag, driverTag, driverLoadTag, localBaseTag, derivedTag] {
            try? await runtime.deleteImage(tag)
        }
        for name in [String(builder), automaticBuilder] {
            _ = try? await docker.run(["buildx", "rm", name], timeout: .seconds(10))
        }
        await server.stop()
    }
    @Sendable func verifyRunnable(_ tag: String) async throws {
        #expect(try await runtime.image(tag)["configuration"]["name"].string.hasSuffix(tag))
        let result = try await call([
            "run", "--name", String(builder), "--network", "none", "--memory", "256m", "--cpus", "1",
            tag, "cat", "/result",
        ])
        #expect(result.trimmingCharacters(in: .whitespacesAndNewlines) == "session-context")
        try await removeProofContainer()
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
        let loaded = try await call(["image", "load", "--input", image])
        #expect(loaded.contains("Loaded image:"))
        #expect(try await runtime.image(imageTag)["configuration"]["name"].string.hasSuffix(imageTag))
        _ = try await call([
            "buildx", "build", "--builder", String(builder), "--progress", "plain",
            "--secret", "id=proof,src=" + secret, "--target", "build",
            "--load", "--tag", loadTag, context,
        ])
        try await verifyRunnable(loadTag)
        _ = try await call([
            "buildx", "create", "--name", automaticBuilder, "--driver", "remote",
            "--driver-opt", "default-load=true", "unix://" + server.socket,
        ])
        _ = try await call([
            "buildx", "build", "--builder", automaticBuilder, "--progress", "plain",
            "--secret", "id=proof,src=" + secret, "--target", "build",
            "--tag", automaticTag, context,
        ])
        try await verifyRunnable(automaticTag)
        let driverInfo = try await call(["buildx", "inspect", "default", "--bootstrap"])
        #expect(driverInfo.contains("docker"))
        #expect(driverInfo.contains("running"))
        let iidFile = directory + "/driver-iid"
        _ = try await call([
            "buildx", "build", "--builder", "default", "--progress", "plain", "--no-cache",
            "--secret", "id=proof,src=" + secret, "--target", "build", "--tag", driverTag,
            "--iidfile", iidFile, context,
        ])
        let iid = try String(contentsOfFile: iidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await call(["image", "inspect", iid])
        try await verifyRunnable(driverTag)
        _ = try await call([
            "build", "--progress", "plain", "--load",
            "--secret", "id=proof,src=" + secret, "--target", "build", "--tag", driverLoadTag, context,
        ])
        try await verifyRunnable(driverLoadTag)
        let driverOutput = directory + "/driver-output"
        _ = try await call([
            "buildx", "build", "--builder", "default", "--progress", "plain",
            "--secret", "id=proof,src=" + secret, "--output", "type=local,dest=" + driverOutput, context,
        ])
        #expect(try String(contentsOfFile: driverOutput + "/result", encoding: .utf8) == "session-context")
        #expect(try FileManager.default.contentsOfDirectory(atPath: driverOutput) == ["result"])
        let localContext = directory + "/local-context"
        try privateDirectory(localContext)
        try Data("FROM alpine:3.22\nRUN dd if=/dev/zero of=/base-data bs=1024 count=160\nENV DOCKAIR_BASE=local\n".utf8)
            .write(to: URL(fileURLWithPath: localContext + "/Dockerfile"))
        _ = try await call(["buildx", "build", "--tag", localBaseTag, localContext])
        // A local image name matching a Dockerfile stage must not replace that
        // stage. Source policy applies only to resolved image sources.
        try Data(
            """
            ARG BASE_IMAGE=alpine:3.22
            FROM alpine:3.22 AS \(localBaseName)
            RUN printf stage-correct > /stage
            FROM ${BASE_IMAGE}
            RUN test "$DOCKAIR_BASE" = local && test "$(wc -c < /base-data)" = 163840
            COPY --from=\(localBaseName) /stage /stage
            CMD ["cat", "/stage"]
            """.utf8
        ).write(to: URL(fileURLWithPath: localContext + "/Dockerfile"))
        _ = try await call([
            "buildx", "build", "--no-cache", "--build-arg", "BASE_IMAGE=" + localBaseTag,
            "--tag", derivedTag, localContext,
        ])
        #expect(
            try await call([
                "run", "--name", String(builder), "--network", "none", "--memory", "256m", "--cpus", "1", derivedTag,
            ]).trimmingCharacters(in: .whitespacesAndNewlines) == "stage-correct")
        try await removeProofContainer()
        // An explicit pull must consult the registry rather than silently
        // substituting the native local-only base.
        let pull = try await docker.run(
            [
                "buildx", "build", "--pull", "--progress", "plain", "--build-arg", "BASE_IMAGE=" + localBaseTag,
                localContext,
            ], timeout: .seconds(60))
        let pullOutput = String(decoding: pull.stdout + pull.stderr, as: UTF8.self)
        #expect(pull.code != 0)
        #expect(pullOutput.contains("failed to resolve source metadata for docker.io/library/" + localBaseTag))
        await cleanup()
        #expect(try await runtime.container("buildkit")["status"]["state"].string == "running")
    } catch {
        await cleanup()
        throw error
    }
}

func isolatedBuildxClient(directory: String, socket: String) throws -> ProcessRunner {
    var environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("BUILDX_") && !$0.key.hasPrefix("BUILDKIT_")
    }
    let config = directory + "/docker-config"
    environment["DOCKER_CONFIG"] = config
    environment["DOCKER_HOST"] = "unix://" + socket
    environment["DOCKER_BUILDKIT"] = "1"
    try privateDirectory(config)
    // Homebrew installs Buildx through cliPluginsExtraDirs in the user's config.
    // Keep credentials and builder selection isolated while retaining that binary.
    if let buildx = try? executablePath("docker-buildx") {
        let plugins = config + "/cli-plugins"
        try privateDirectory(plugins)
        try FileManager.default.createSymbolicLink(atPath: plugins + "/docker-buildx", withDestinationPath: buildx)
    }
    return ProcessRunner(binary: try executablePath("docker"), environment: environment)
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILDX_CACHE_MOUNT"] == "1"))
func nativeDockerDriverReusesCacheMount() async throws {
    let runtime = try await NativeRuntime()
    let baseline = try await capturePhase2Profile(runtime)
    let builder = try #require(baseline.containers["buildkit"], "Configure the managed Apple builder first")
    try #require(["running", "stopped"].contains(builder))
    _ = try await runtime.image("alpine:3.22")
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let context = directory + "/context"
    try privateDirectory(context)
    let cacheID = "dockair-mount-" + newID()
    try Data(cacheID.utf8).write(to: URL(fileURLWithPath: context + "/invocation"))
    let socket = directory + "/docker.sock"
    let docker = try isolatedBuildxClient(directory: directory, socket: socket)
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: socket)

    func build(_ round: String, id: String, command: String) async throws -> String {
        // The COPY invalidates earlier test runs; the different commands invalidate earlier rounds.
        // --no-cache can discard exec cache mounts, which would invalidate this check.
        let dockerfile = """
            FROM alpine:3.22 AS build
            COPY invocation /invocation
            RUN --mount=type=cache,target=/cache,id=\(id) \(command)
            FROM scratch
            COPY --from=build /proof /proof

            """
        try Data(dockerfile.utf8).write(to: URL(fileURLWithPath: context + "/Dockerfile"))
        let output = directory + "/" + round
        _ = try await docker.checked(
            [
                "buildx", "build", "--builder", "default", "--platform=linux/arm64", "--network=none",
                "--progress=plain", "--output=type=local,dest=" + output, context,
            ], timeout: .seconds(180))
        try #require(try FileManager.default.contentsOfDirectory(atPath: output) == ["proof"])
        return try String(contentsOfFile: output + "/proof", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func cleanup() async throws {
        await server.stop()
        if builder == "stopped", try await runtime.container("buildkit")["status"]["state"].string == "running" {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
        try #require(try await capturePhase2Profile(runtime) == baseline, "Buildx cache test changed native inventory")
    }
    do {
        let inspection = try await docker.checked(
            ["buildx", "inspect", "default", "--bootstrap"], timeout: .seconds(90))
        let lines = String(decoding: inspection, as: UTF8.self).split(separator: "\n").map {
            $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        try #require(lines.contains("Driver: docker"))
        let seeded = try await build(
            "seed", id: cacheID,
            command: "test ! -e /cache/marker && cat /proc/sys/kernel/random/uuid | tee /cache/marker > /proof")
        try #require(UUID(uuidString: seeded) != nil)
        let control = try await build(
            "control", id: cacheID + "-fresh", command: "test ! -e /cache/marker && echo empty > /proof")
        try #require(control == "empty")
        let recovered = try await build(
            "reuse", id: cacheID, command: "cp /cache/marker /proof && rm /cache/marker")
        try #require(recovered == seeded)
        print("Docker driver cache mount recovered guest UUID \(recovered) across builds. Fresh cache ID was empty.")
    } catch {
        do { try await cleanup() } catch let failure { Issue.record("Cache mount test cleanup failed: \(failure)") }
        throw error
    }
    try await cleanup()
}
