import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DOCKER_DRIVER_INDEX"] == "1"))
func nativeDockerDriverMultiPlatformBuildExportAndLoad() async throws {
    let runtime = try await NativeRuntime()
    let baseline = try await capturePhase2Profile(runtime)
    let builder = try #require(baseline.containers["buildkit"], "Configure the managed Apple builder first")
    try #require(["running", "stopped"].contains(builder))
    let token = String(newID().prefix(16))
    let name = "driver-" + token
    let repository = "dockair.invalid/" + name
    let tags = ["file", "default", "load"].map { repository + ":" + $0 }
    let extraTag = repository + ":also-loaded"
    let ownedTags = Set(tags + [extraTag])
    try #require(baseline.images.allSatisfy { !$0.hasPrefix(repository + ":") })
    let directory = try temporaryDirectory()
    let context = directory + "/context"
    try privateDirectory(context)
    try await prepareDockerDriverMatrix(directory: directory, context: context, token: token)
    let plugins = directory + "/client/cli-plugins"
    try privateDirectory(plugins)
    try FileManager.default.createSymbolicLink(
        atPath: plugins + "/docker-buildx", withDestinationPath: try executablePath("docker-buildx"))
    var environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("BUILDX_") && !$0.key.hasPrefix("BUILDKIT_")
            && !$0.key.hasPrefix("DOCKAIR_")
    }
    environment["DOCKER_CONFIG"] = directory + "/client"
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let cli = ["--context", name]
    let build =
        cli + [
            "buildx", "build", "--builder", name, "--platform", "linux/arm64,linux/amd64", "--network", "none",
            "--progress", "plain",
        ]
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    func verifyArchive(_ archive: String, tag: String, provenance: Bool) async throws -> String {
        let verifier = ProcessRunner(binary: try executablePath("python3"))
        let args = [
            root.appendingPathComponent("scripts/verify-multiplatform-oci.py").path, archive, tag, token, context,
        ]
        let data = try await verifier.checked(args + (provenance ? ["--provenance"] : []))
        let digests = try JSONDecoder().decode([String].self, from: data)
        try #require(Set(digests).count == 3)
        print(
            "\(tag) OCI index \(digests[0]); two verified architecture-specific manifests \(digests.dropFirst().joined(separator: ", "))\(provenance ? "; per-platform provenance verified" : "")"
        )
        return digests[0]
    }
    func cleanup() async throws {
        for record in store.snapshot().containers.values {
            _ = try await gateway.deleteContainer(
                Request(method: "DELETE", uri: "/containers/\(record.id)?force=true"), ref: record.id)
        }
        let rows = try await runtime.images()
        let owned = rows.filter { ownedTags.contains($0["buildReference"].string) }
        let imported = Set(owned.map { $0["configuration"]["descriptor"]["digest"].string })
        for row in rows {
            let key = row["buildReference"].string
            let digest = row["configuration"]["descriptor"]["digest"].string
            let original = try phase2ImageIdentity(image: row)
            if ownedTags.contains(key)
                || (key == "untagged@" + digest && imported.contains(digest) && !baseline.images.contains(original))
            {
                try await runtime.untagImage(key)
            }
        }
        if builder == "stopped", try await runtime.container("buildkit")["status"]["state"].string == "running" {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
    }
    do {
        _ = try await docker.checked(["context", "create", name, "--docker", "host=unix://" + server.socket])
        let info = try await docker.checked(cli + ["buildx", "inspect", name], timeout: .seconds(60))
        let driverLines = String(decoding: info, as: UTF8.self).split(separator: "\n").map {
            $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        try #require(driverLines.contains("Driver: docker"))
        print("Buildx selected named Docker driver \(name)")
        let archive = directory + "/file.tar"
        _ = try await docker.checked(
            build + ["--provenance=false", "-t", tags[0], "--output", "type=oci,dest=" + archive, context],
            timeout: .seconds(180))
        _ = try await verifyArchive(archive, tag: tags[0], provenance: false)
        let fileOnly = try await runtime.images()
        try #require(
            !fileOnly.contains { $0["buildReference"].string == tags[0] },
            "file-only export should not install a native image")
        for (index, tag) in tags.dropFirst().enumerated() {
            let defaultBuild = index == 0
            let iid = directory + "/iid-\(index)"
            let metadata = directory + "/metadata-\(index).json"
            _ = try await docker.checked(
                build + ["-t", tag, "--iidfile", iid, "--metadata-file", metadata]
                    + (defaultBuild ? [] : ["--load", "--provenance=false", "-t", extraTag]) + [context],
                timeout: .seconds(180))
            let saved = directory + "/stored-\(index).tar"
            try await runtime.saveImages([tag], to: saved)
            let digest = try await verifyArchive(saved, tag: tag, provenance: defaultBuild)
            try #require(try await runtime.image(tag)["configuration"]["descriptor"]["digest"].string == digest)
            let response = try JSON.decode(Data(contentsOf: URL(fileURLWithPath: metadata)))
            let imageID = try String(contentsOfFile: iid, encoding: .utf8).trimmingCharacters(
                in: .whitespacesAndNewlines)
            try #require(imageID == digest && response["containerimage.digest"].string == digest)
            if !defaultBuild {
                try #require(
                    try await runtime.image(extraTag)["configuration"]["descriptor"]["digest"].string == digest)
            }
            for arch in ["arm64", "amd64"] {
                let platform = "linux/" + arch
                let output = try await docker.checked(
                    cli + [
                        "run", "--rm", "--pull=never", "--platform", platform, "--network", "none", "--memory", "256m",
                        "--cpus", "1", tag,
                    ], timeout: .seconds(90))
                let receipt = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let words = receipt.split(separator: " ").map(String.init)
                try #require(words.count == 4 && Array(words.prefix(3)) == ["matrix", token, platform])
                let expectedMachine = arch == "arm64" ? "aarch64" : "x86_64"
                try #require(words[3] == expectedMachine)
                print("\(tag) ran the \(platform) ELF; guest uname.machine=\(words[3]) marker=\(token)")
            }
        }
        try await cleanup()
    } catch {
        do { try await cleanup() } catch { Issue.record("Docker driver test cleanup failed: \(error)") }
        await server.stop()
        if try await capturePhase2Profile(runtime) == baseline {
            try FileManager.default.removeItem(atPath: directory)
        } else {
            Issue.record("Native inventory changed; retained fixture \(directory)")
        }
        throw error
    }
    await server.stop()
    try #require(try await capturePhase2Profile(runtime) == baseline, "retained fixture \(directory)")
    try FileManager.default.removeItem(atPath: directory)
    print(
        "Docker driver restored \(baseline.containers.count) containers, \(baseline.networks.count) networks, \(baseline.volumes.count) volumes and \(baseline.images.count) image references."
    )
}

private func prepareDockerDriverMatrix(directory: String, context: String, token: String) async throws {
    let source = """
        package main
        import ("fmt"; "runtime"; "syscall")
        func main() {
            var info syscall.Utsname
            if err := syscall.Uname(&info); err != nil { panic(err) }
            var machine []byte
            for _, c := range info.Machine { if c == 0 { break }; machine = append(machine, byte(c)) }
            fmt.Printf("matrix %s %s/%s %s\\n", "\(token)", runtime.GOOS, runtime.GOARCH, machine)
        }
        """
    try await compileLinuxProbes(source, directory: directory, context: context)
    try Data(
        """
        FROM scratch
        ARG TARGETARCH
        COPY probe-$TARGETARCH /probe
        LABEL com.dockair.matrix="\(token)"
        ENTRYPOINT ["/probe"]

        """.utf8
    ).write(to: URL(fileURLWithPath: context + "/Dockerfile"))
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DOCKER_DRIVER_PUSH"] == "1"))
func nativeDockerDriverMultiPlatformRegistryPush() async throws {
    let runtime = try await NativeRuntime()
    let baseline = try await capturePhase2Profile(runtime)
    let original = try #require(baseline.containers["buildkit"])
    try #require(["running", "stopped"].contains(original))
    let token = String(newID().prefix(20))
    let directory = try temporaryDirectory()
    let context = directory + "/context"
    try privateDirectory(context)
    try await prepareDockerDriverMatrix(directory: directory, context: context, token: token)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let script = root.appendingPathComponent("scripts/verify-buildx-registry-push.py").path
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    // Remove only this fixture’s native keys. Apple can also leave a digest-only key for its imported root.
    func cleanup() async throws {
        let rows = try await runtime.images()
        let owned = rows.filter { $0["buildReference"].string.contains("/dockair/push-" + token + ":") }
        let digests = Set(owned.map { $0["configuration"]["descriptor"]["digest"].string })
        for row in rows {
            let ref = row["buildReference"].string
            let digest = row["configuration"]["descriptor"]["digest"].string
            if owned.contains(where: { $0["buildReference"].string == ref })
                || (ref == "untagged@" + digest && digests.contains(digest)
                    && !baseline.images.contains(ref + "|" + digest))
            {
                try await runtime.untagImage(ref)
            }
        }
        if original == "stopped", try await runtime.container("buildkit")["status"]["state"].string == "running" {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
        try #require(
            try await capturePhase2Profile(runtime) == baseline, "Native inventory changed; retained \(directory)")
    }
    do {
        let python = ProcessRunner(
            binary: try executablePath("python3"), environment: ProcessInfo.processInfo.environment)
        let result = try await python.checked([script, directory, token, binary], timeout: .seconds(300))
        print(String(decoding: result, as: UTF8.self))
        try await cleanup()
    } catch {
        do { try await cleanup() } catch { Issue.record("Buildx push cleanup failed: \(error)") }
        print("Buildx push receipt directory " + directory)
        throw error
    }
    try FileManager.default.removeItem(atPath: directory)
}
