import Darwin
import Foundation
import Testing

@testable import DockAirCore

/// The worker has its own writable root disk and an enabled Rosetta device, like Apple's
/// managed builder. A second empty worker verifies cache portability through the host.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILDX_PLATFORM_RUN"] == "1"))
func nativeRemoteBuildxCacheReuseAndCrossPlatformRun() async throws {
    let directory = try temporaryDirectory()
    var retain = false
    defer {
        if retain {
            print("Buildx platform fixture retained at " + directory)
        } else {
            try? FileManager.default.removeItem(atPath: directory)
        }
    }
    let token = String(newID().prefix(16))
    let worker = "dockair-remote-" + token
    let freshWorker = worker + "-fresh"
    let owner = "test.dockair.buildx-owner"
    let context = directory + "/context"
    try privateDirectory(context)
    let goSource = """
        package main
        import ("fmt"; "os"; "runtime")
        func must(err error) { if err != nil { panic(err) } }
        func main() {
            round, err := os.ReadFile("/round"); must(err)
            if string(round) == "portable" {
                // A re-executed RUN gets a new UUID. Identical output on a fresh worker
                // proves the original RUN result came from the exported build cache.
                nonce, err := os.ReadFile("/proc/sys/kernel/random/uuid"); must(err)
                must(os.WriteFile("/result", nonce, 0644))
                return
            }
            previous, err := os.ReadFile("/cache/marker")
            proof := "\(token) linux/arm64 seed"
            switch string(round) {
            case "seed":
                if !os.IsNotExist(err) { panic("seed requires a fresh private cache") }
                must(os.WriteFile("/cache/marker", []byte(proof), 0644))
            case "reuse", "matrix":
                must(err)
                if string(previous) != proof { panic("wrong cache marker") }
            default:
                panic("unexpected round")
            }
            result := fmt.Sprintf("\(token) linux/%s %s previous=%s", runtime.GOARCH, round, previous)
            must(os.WriteFile("/result", []byte(result), 0644))
        }
        """
    try await compileLinuxProbes(goSource, directory: directory, context: context)
    let dockerfile = """
        FROM scratch AS build
        ARG TARGETARCH
        COPY probe-$TARGETARCH /probe
        COPY round /round
        RUN --mount=type=cache,id=matrix-proof,target=/cache ["/probe"]
        FROM scratch
        COPY --from=build /result /proof

        """
    try Data(dockerfile.utf8).write(to: URL(fileURLWithPath: context + "/Dockerfile"))
    let dockerConfig = directory + "/docker-config"
    try privateDirectory(dockerConfig + "/cli-plugins")
    try FileManager.default.createSymbolicLink(
        atPath: dockerConfig + "/cli-plugins/docker-buildx", withDestinationPath: try executablePath("docker-buildx"))
    var env = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("BUILDX_") && !$0.key.hasPrefix("BUILDKIT_")
    }
    env["DOCKER_CONFIG"] = dockerConfig
    env["DOCKAIR_HOME"] = directory + "/state"
    try privateDirectory(directory + "/state")
    // This build needs only the explicit remote endpoint. An unintended Engine call must fail.
    env["DOCKER_HOST"] = "unix://" + directory + "/unused-docker.sock"
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: env)
    let apple = ProcessRunner(binary: try executablePath("container"))
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary = env["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let runtime = try await NativeRuntime()
    let shim = "ghcr.io/apple/container-builder-shim/builder:0.13.3"
    let selectedInit =
        ProcessInfo.processInfo.environment["DOCKAIR_INIT_IMAGE"]
        ?? "ghcr.io/apple/containerization/vminit:0.54.0"
    for image in [shim, selectedInit] { _ = try await runtime.image(image) }
    let baseline = try await capturePhase2Profile(runtime)
    try #require(baseline.containers[worker] == nil && baseline.containers[freshWorker] == nil)
    var transport: pid_t?

    func removeOwnedWorker(_ worker: String) async throws {
        if let resource = try await runtime.containers().first(where: { $0["id"].string == worker }) {
            try #require(resource["configuration"]["labels"][owner].string == token)
            try await runtime.delete(worker, force: true)
        }
    }
    func transportExited(_ child: pid_t) throws -> Bool {
        while true {
            let result = waitpid(child, nil, WNOHANG)
            if result == 0 { return false }
            if result == child || (result == -1 && errno == ECHILD) {
                transport = nil
                return true
            }
            if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }
    func stopTransport() async throws {
        guard let child = transport else { return }
        for (signal, seconds) in [(SIGTERM, 10), (SIGKILL, 5)] {
            if try transportExited(child) { return }
            guard kill(child, signal) == 0 || errno == ESRCH else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let deadline = ContinuousClock.now + .seconds(seconds)
            while ContinuousClock.now < deadline {
                if try transportExited(child) { return }
                if Task.isCancelled && signal == SIGTERM { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        throw APIError(500, "Timed out stopping the fixture's BuildKit CLI process \(child)")
    }
    func cleanup() async throws {
        try await stopTransport()
        try await removeOwnedWorker(worker)
        try await removeOwnedWorker(freshWorker)
        try #require(try await capturePhase2Profile(runtime) == baseline, "native inventory changed after Buildx")
    }

    func startOwnedWorker(_ worker: String, socket: String) async throws {
        _ = try await apple.checked(
            [
                "run", "--detach", "--name", worker, "--network", "none", "--rosetta", "--platform", "linux/arm64",
                "--label", owner + "=" + token, "--cpus", "2", "--memory", "2g", "--cap-add", "ALL", "--tmpfs", "/run",
                "--init-image", selectedInit, "--entrypoint", "/bin/sh", shim, "-ec",
                "exec buildkitd --addr unix:///run/buildkit/buildkitd.sock --root /var/lib/dockair-buildkit "
                    + "--oci-worker-labels test.dockair.worker=\(worker) "
                    + "--oci-worker=true --containerd-worker=false --oci-worker-snapshotter=native --oci-worker-net=host",
            ], timeout: .seconds(120))
        let info = try await runtime.container(worker)
        try #require(info["configuration"]["labels"][owner].string == token && info["status"]["networks"].array.isEmpty)
        try #require(info["configuration"]["rosetta"].bool, "the disposable arm64 worker must enable Rosetta")
        let ready = ContinuousClock.now + .seconds(30)
        while true {
            do {
                try await checkBuildKit(runtime, worker: worker)
                break
            } catch {
                guard ContinuousClock.now < ready, containerState(try await runtime.container(worker)) == "running"
                else {
                    throw error
                }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        // Keep ownership of the foreground child through waitpid. Foundation's waitUntilExit can park a
        // cooperative executor thread in its run loop after the CLI has already exited on macOS.
        var arguments = [binary, "buildkit", "--worker", worker, "--socket", socket].map { strdup($0) } + [nil]
        var environment = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for argument in arguments { free(argument) }
            for variable in environment { free(variable) }
        }
        var child: pid_t = 0
        let code = posix_spawn(&child, binary, nil, nil, &arguments, &environment)
        guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        transport = child
        let socketDeadline = ContinuousClock.now + .seconds(30)
        while !FileManager.default.fileExists(atPath: socket), ContinuousClock.now < socketDeadline {
            if try transportExited(child) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(
            transport != nil && FileManager.default.fileExists(atPath: socket), "CLI failed to serve \(worker)")
        _ = try await docker.checked([
            "buildx", "create", "--name", worker, "--driver", "remote", "unix://" + socket,
        ])
        let inspection = try await docker.checked(["buildx", "inspect", "--bootstrap", worker], timeout: .seconds(60))
        let lines = String(decoding: inspection, as: UTF8.self).split(separator: "\n").map {
            $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        try #require(lines.contains("test.dockair.worker: " + worker), "Buildx did not reach the selected worker")
        print("Signed DockAir BuildKit endpoint served worker \(worker)")
    }
    do {
        try await startOwnedWorker(worker, socket: directory + "/buildkit.sock")
        for round in ["seed", "reuse", "matrix"] {
            // Different context bytes force the COPY and the following RUN to execute again.
            // --no-cache can invalidate cache mounts themselves, and a CACHED result is not evidence of reuse.
            try Data(round.utf8).write(to: URL(fileURLWithPath: context + "/round"))
            let multi = round == "matrix"
            let platforms = multi ? "linux/arm64,linux/amd64" : "linux/arm64"
            let output = directory + "/out-" + round
            let run = try await docker.run(
                [
                    "buildx", "build", "--builder", worker, "--platform", platforms, "--network", "none",
                    "--progress", "plain", "--provenance=false", "--output", "type=local,dest=" + output, context,
                ], timeout: .seconds(150))
            guard run.code == 0 else {
                let log = String(decoding: (run.stdout + run.stderr).suffix(8192), as: UTF8.self)
                throw APIError(502, "Buildx remote \(round) (\(platforms)) failed: " + log)
            }
            for arch in multi ? ["arm64", "amd64"] : ["arm64"] {
                let path = output + (multi ? "/linux_" + arch : "") + "/proof"
                let result = try String(contentsOfFile: path, encoding: .utf8)
                let prior = round == "seed" ? "" : token + " linux/arm64 seed"
                try #require(result == "\(token) linux/\(arch) \(round) previous=\(prior)")
                print("Buildx remote RUN verified: \(result)")
            }
        }

        let cache = directory + "/portable-cache"
        try Data("portable".utf8).write(to: URL(fileURLWithPath: context + "/round"))
        func buildNonce(_ builder: String, _ output: String, _ cacheArgs: [String]) async throws -> UUID {
            let destination = directory + "/" + output
            _ = try await docker.checked(
                [
                    "buildx", "build", "--builder", builder, "--platform", "linux/arm64", "--network", "none",
                    "--progress", "plain", "--provenance=false", "--output", "type=local,dest=" + destination,
                ]
                    + cacheArgs + [context], timeout: .seconds(150))
            let proof = try String(contentsOfFile: destination + "/proof", encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return try #require(UUID(uuidString: proof))
        }
        let original = try await buildNonce(
            worker, "exported-proof", ["--cache-to", "type=local,mode=max,dest=" + cache])
        let index = try JSON.decode(Data(contentsOf: URL(fileURLWithPath: cache + "/index.json")))
        try #require(!index["manifests"].array.isEmpty)
        try await stopTransport()
        try await removeOwnedWorker(worker)
        try await startOwnedWorker(freshWorker, socket: directory + "/fresh-buildkit.sock")
        let restored = try await buildNonce(freshWorker, "imported-proof", ["--cache-from", "type=local,src=" + cache])
        try #require(restored == original, "the fresh worker re-executed the exported RUN")
        let reexecuted = try await buildNonce(freshWorker, "uncached-proof", ["--no-cache"])
        try #require(reexecuted != original, "an uncached RUN must generate a new UUID")
        print("Local cache export/import verified across two workers: \(original), uncached control \(reexecuted)")
    } catch {
        do { try await cleanup() } catch let cleanupError {
            retain = true
            Issue.record("Buildx platform cleanup failed: \(cleanupError)")
        }
        throw error
    }
    do { try await cleanup() } catch {
        retain = true
        throw error
    }
}
