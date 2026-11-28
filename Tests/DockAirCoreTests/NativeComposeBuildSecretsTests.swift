import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_BUILD_SECRETS"] == "1"))
func nativeDockAirComposeBuildSecrets() async throws {
    let runtime = try await NativeRuntime()
    _ = try await runtime.image("alpine:3.22")
    let before = try await capturePhase2Profile(runtime)
    let builder = try #require(before.containers["buildkit"])
    try #require(["running", "stopped"].contains(builder))
    let project = "buildsecrets-" + String(newID().prefix(12))
    let image = "dockair.invalid/" + project + ":dev"
    try #require(!before.images.contains { $0.hasPrefix(image + "|") })
    let work = try temporaryDirectory()
    let context = work + "/context"
    try privateDirectory(context)
    let secret = URL(fileURLWithPath: work + "/token,one")
    let expected = URL(fileURLWithPath: work + "/reference")
    let token = Data(newID().utf8)
    let wrong = Data(newID().utf8)
    try token.write(to: secret)
    try token.write(to: expected)
    let revision = URL(fileURLWithPath: context + "/revision")
    try Data("one".utf8).write(to: revision)
    let dockerfile = """
        FROM alpine:3.22 AS authenticated
        COPY revision /input
        RUN --mount=type=secret,id=token,required=true --mount=type=secret,id=verifier,required=true \\
            (cmp -s /run/secrets/token /run/secrets/verifier || exit 17) && cp /input /receipt
        FROM alpine:3.22
        COPY --from=authenticated /receipt /receipt
        CMD ["sleep", "600"]
        """
    try Data(dockerfile.utf8).write(to: URL(fileURLWithPath: context + "/Dockerfile"))
    let yaml = """
        services:
          app:
            image: \(image)
            network_mode: none
            pull_policy: never
            build:
              context: ./context
              network: none
              no_cache: true
              secrets:
                - token
                - source: reference
                  target: verifier
        secrets:
          token: {file: './token,one'}
          reference: {file: ./reference}
        """
    let file = work + "/compose.yaml"
    try Data(yaml.utf8).write(to: URL(fileURLWithPath: file))
    let socket = work + "/docker.sock"
    let state = work + "/state"
    let endpoint = ["--socket", socket, "--data-dir", state]
    let client = work + "/client"
    try privateDirectory(client + "/cli-plugins")
    for plugin in ["docker-compose", "docker-buildx"] {
        try FileManager.default.createSymbolicLink(
            atPath: client + "/cli-plugins/" + plugin, withDestinationPath: try executablePath(plugin))
    }
    var env = ProcessInfo.processInfo.environment.filter { key, _ in
        !["DOCKER_", "DOCKAIR_", "COMPOSE_", "BUILDKIT_", "BUILDX_"].contains(where: key.hasPrefix)
    }
    env["DOCKER_CONFIG"] = client
    env["DOCKER_HOST"] = "unix://" + socket
    env["DOCKAIR_DEFAULT_NETWORK_ANCHOR"] = "0"
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let cli = ProcessRunner(binary: binary, environment: env)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: env)
    let compose = ["compose", "--socket", socket, "-f", file, "-p", project]
    let app = project + "-app-1"
    func run(_ args: [String], expectFailure: Bool = false) async throws {
        let result = try await cli.run(compose + args, timeout: .seconds(200))
        let output = result.stderr + result.stdout
        try #require(output.range(of: token) == nil && output.range(of: wrong) == nil)
        let text = String(decoding: output, as: UTF8.self)
        if expectFailure {
            try #require(result.code != 0 && text.contains("exit code: 17"), "\(text)")
        } else {
            try #require(result.code == 0, "\(text)")
        }
    }
    func checkApp(_ receipt: String) async throws -> String {
        try #require(try await docker.checked(["exec", app, "cat", "/receipt"]) == Data(receipt.utf8))
        _ = try await docker.checked([
            "exec", app, "sh", "-ec", "test ! -e /run/secrets/token && test ! -e /run/secrets/verifier",
        ])
        let view = try JSON.decode(try await docker.checked(["inspect", app])).array
        let container = try #require(view.first)
        try #require(container["Mounts"].array.isEmpty && container["State"]["Running"].bool)
        return container["Id"].string
    }
    func cleanup() async throws {
        try await run(["down"])
        _ = try await cli.checked(["stop"] + endpoint)
        if try await runtime.imageReferenceNames().contains(image) { try await runtime.untagImage(image) }
        if builder == "stopped", try await runtime.container("buildkit")["status"]["state"].string == "running" {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
        try #require(try await capturePhase2Profile(runtime) == before, "Retained fixture \(work)")
        try FileManager.default.removeItem(atPath: work)
    }
    _ = try await cli.checked(["start"] + endpoint)
    do {
        try await run(["build"])
        try #require(try await docker.checked(["ps", "-aq"]).isEmpty)
        try FileManager.default.removeItem(at: secret)
        try await run(["up", "--no-build", "-d", "--wait"])
        let original = try await checkApp("one")
        try wrong.write(to: secret)
        try await run(["up", "--build", "-d", "--wait"], expectFailure: true)
        try #require(try await checkApp("one") == original)
        try token.write(to: secret)
        try Data("two".utf8).write(to: revision)
        try await run(["up", "--build", "-d", "--wait"])
        try #require(try await checkApp("two") != original)
        let archive = work + "/image.tar"
        _ = try await docker.checked(["save", "-o", archive, image], timeout: .seconds(100))
        // Look in every layer, including files deleted in a later layer. Only file paths
        // are process arguments. A match fails without printing the synthetic token.
        let scan = """
            import json, pathlib, sys, tarfile
            needle = pathlib.Path(sys.argv[2]).read_bytes()
            assert needle
            with tarfile.open(sys.argv[1]) as outer:
                members = {m.name.removeprefix("./"): m for m in outer.getmembers()}
                def blob(desc):
                    algo, digest = desc["digest"].split(":")
                    return outer.extractfile(members[f"blobs/{algo}/{digest}"])
                # DockAir exports the stock runtime's OCI image layout.
                queue = json.load(outer.extractfile(members["index.json"]))["manifests"]
                inspected = 0
                while queue:
                    manifest = json.load(blob(queue.pop()))
                    if "manifests" in manifest:
                        queue.extend(manifest["manifests"])
                        continue
                    assert needle not in blob(manifest["config"]).read()
                    assert manifest["layers"]
                    for desc in manifest["layers"]:
                        if desc["mediaType"] == "application/vnd.in-toto+json":
                            # Scan the attestation itself for the disposable secret.
                            assert needle not in blob(desc).read()
                            continue
                        with tarfile.open(fileobj=blob(desc), mode="r|*") as layer:
                            inspected += 1
                            for entry in layer:
                                assert needle not in entry.name.encode() and needle not in entry.linkname.encode()
                                if entry.isfile():
                                    assert needle not in layer.extractfile(entry).read()
                assert inspected
            """
        _ = try await ProcessRunner(binary: try executablePath("python3")).checked(["-c", scan, archive, expected.path])
    } catch {
        do { try await cleanup() } catch { Issue.record("Compose build secret cleanup failed: \(error)") }
        throw error
    }
    try await cleanup()
}
