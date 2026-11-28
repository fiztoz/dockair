import Foundation
import Testing

@testable import DockAirCore

/// BuildKit does a single networkless, multi-platform solve on an isolated worker. COPY places a
/// genuinely cross-compiled Linux ELF into each scratch image. Execution exercises both guest platforms.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_MULTIPLATFORM"] == "1"))
func nativeTwoPlatformBuildExportAndExecute() async throws {
    let directory = try temporaryDirectory()
    var retained = false
    defer {
        if retained {
            print("multi-platform fixture retained at " + directory)
        } else {
            try? FileManager.default.removeItem(atPath: directory)
        }
    }
    let context = directory + "/context"
    let output = directory + "/output"
    try privateDirectory(context)
    try privateDirectory(output)
    let token = String(newID().prefix(20))
    let worker = "dockair-matrix-" + token
    let tag = "dockair.invalid/" + worker + ":test"
    let platformNames = ["arm64", "amd64"]
    let goSource = """
        package main
        import ("fmt"; "runtime")
        func main() { fmt.Printf("matrix %s %s/%s\\n", "\(token)", runtime.GOOS, runtime.GOARCH) }
        """
    try await compileLinuxProbes(goSource, directory: directory, context: context)
    let dockerfile = """
        FROM scratch
        ARG TARGETARCH
        COPY probe-$TARGETARCH /probe
        LABEL com.dockair.matrix="\(token)"
        ENTRYPOINT ["/probe"]

        """
    try Data(dockerfile.utf8).write(to: URL(fileURLWithPath: context + "/Dockerfile"))
    let shim = "ghcr.io/apple/container-builder-shim/builder:0.13.3"
    let runtime = try await NativeRuntime()
    _ = try await runtime.image(shim)
    if let selected = ProcessInfo.processInfo.environment["DOCKAIR_INIT_IMAGE"] {
        _ = try await runtime.image(selected)
    }
    let before = try await capturePhase2Profile(runtime)
    try #require(!before.images.contains { $0.hasPrefix(tag + "|") })
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let socket = directory + "/docker.sock"
    let server = try await GatewayServer.start(gateway: gateway, socket: socket)
    let docker = ProcessRunner(binary: try executablePath("docker"))
    let dockerArgs = ["--host", "unix://" + socket]
    let buildctl = ["exec", worker, "/usr/bin/buildctl", "--addr", "unix:///run/buildkit/buildkitd.sock"]
    var exported = Set<String>()

    func cleanup() async throws {
        await server.stop()
        for record in store.snapshot().containers.values {
            _ = try await gateway.deleteContainer(
                Request(method: "DELETE", uri: "/containers/\(record.id)?force=true&v=true"), ref: record.id)
        }
        for row in try await runtime.images() {
            let key = row["buildReference"].string
            let digest = row["configuration"]["descriptor"]["digest"].string
            guard exported.contains(digest), key == tag || key == "untagged@" + digest,
                !before.images.contains(try phase2ImageIdentity(image: row))
            else { continue }
            try await runtime.deleteImage(key)
        }
        try #require(try await capturePhase2Profile(runtime) == before, "native inventory differs after cleanup")
    }

    do {
        // No shared Buildx builder, buildx driver state, network endpoint, host daemon socket or cache mount.
        _ = try await docker.checked(
            dockerArgs + [
                "run", "-d", "--pull=never", "--name", worker, "--network", "none", "--privileged",
                "--memory", "2g", "--cpus", "2", "--tmpfs", "/run",
                "--mount", "type=bind,source=\(context),target=/context,readonly",
                "--mount", "type=bind,source=\(output),target=/output",
                "--entrypoint", "/bin/sh", shim, "-ec",
                "exec buildkitd --addr unix:///run/buildkit/buildkitd.sock --root /tmp/matrix-cache "
                    + "--oci-worker=true --containerd-worker=false --oci-worker-snapshotter=native --oci-worker-net=host",
            ], timeout: .seconds(120))
        let deadline = ContinuousClock.now + .seconds(40)
        while true {
            let ready = try await docker.run(dockerArgs + buildctl + ["debug", "info"], timeout: .seconds(10))
            if ready.code == 0 { break }
            guard ContinuousClock.now < deadline, containerState(try await runtime.container(worker)) == "running"
            else {
                throw APIError(
                    502, "disposable BuildKit worker unavailable: " + String(decoding: ready.stderr, as: UTF8.self))
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        _ = try await docker.checked(
            dockerArgs + buildctl + [
                "build", "--frontend", "dockerfile.v0", "--local", "context=/context", "--local", "dockerfile=/context",
                "--opt", "platform=linux/arm64,linux/amd64", "--output",
                "type=oci,name=\(tag),dest=/output/result.tar,compression=gzip",
            ], timeout: .seconds(180))
        let archive = output + "/result.tar"
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let result = try await ProcessRunner(binary: try executablePath("python3")).checked([
            root.appendingPathComponent("scripts/verify-multiplatform-oci.py").path, archive, tag, token, context,
        ])
        let digests = try JSONDecoder().decode([String].self, from: result)
        try #require(digests.count == 3 && Set(digests).count == 3)
        exported = Set(digests)
        print("multi-platform OCI index \(digests[0]); distinct arm64 and amd64 ELF payloads verified")
        _ = try await docker.checked(dockerArgs + ["load", "--input", archive], timeout: .seconds(180))
        for arch in platformNames {
            let platform = "linux/" + arch
            let name = worker + "-" + arch
            let ran = try await docker.checked(
                dockerArgs + [
                    "run", "--pull=never", "--name", name, "--platform", platform, "--network", "none",
                    "--memory", "256m", "--cpus", "1", tag,
                ], timeout: .seconds(90))
            try #require(String(decoding: ran, as: UTF8.self) == "matrix \(token) \(platform)\n")
            #expect(try store.container(name).platform == platform)
            print("multi-platform executable returned its compiled target \(platform)")
        }
    } catch {
        if let logs = try? await docker.run(dockerArgs + ["logs", worker], timeout: .seconds(5)) {
            print(
                "disposable worker logs: " + String(decoding: (logs.stdout + logs.stderr).suffix(2048), as: UTF8.self))
        }
        do { try await cleanup() } catch let cleanupError {
            retained = true
            Issue.record("multi-platform cleanup failed: \(cleanupError)")
        }
        throw error
    }
    do { try await cleanup() } catch {
        retained = true
        throw error
    }
}

func compileLinuxProbes(_ goSource: String, directory: String, context: String) async throws {
    let source = directory + "/probe.go"
    try Data(goSource.utf8).write(to: URL(fileURLWithPath: source))
    for arch in ["arm64", "amd64"] {
        var env = ProcessInfo.processInfo.environment
        env.merge([
            "GOOS": "linux", "GOARCH": arch, "CGO_ENABLED": "0", "GOENV": "off", "GOFLAGS": "",
            "GOPROXY": "off", "GOTOOLCHAIN": "local", "GOWORK": "off", "GOCACHE": directory + "/go-cache",
            "GOAMD64": "v1", "GOARM64": "v8.0",
        ]) { _, new in new }
        _ = try await ProcessRunner(binary: try executablePath("go"), environment: env).checked(
            ["build", "-trimpath", "-ldflags=-s -w", "-o", context + "/probe-" + arch, source], timeout: .seconds(120))
    }
}
