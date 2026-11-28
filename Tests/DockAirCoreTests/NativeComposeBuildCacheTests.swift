import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_BUILD_CACHE"] == "1"))
func nativeDockAirComposePortableBuildCache() async throws {
    let environment = ProcessInfo.processInfo.environment
    try #require(environment["DOCKAIR_INIT_IMAGE"] == nil, "This acceptance uses stock Apple guests")
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary = environment["DOCKAIR_TEST_BINARY"] ?? repo.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let runtime = try await NativeRuntime()
    for image in [pinnedBuilderImage, pinnedVminitImage] { _ = try await runtime.image(image) }
    let baseline = try await capturePhase2Profile(runtime)
    let originalBuilder = try #require(baseline.containers["buildkit"])
    try #require(["running", "stopped"].contains(originalBuilder))
    let token = String(newID().prefix(16))
    let owner = "test.dockair.compose-cache-owner"
    let project = "cache-" + token
    let worker = project + "-peer"
    let app = project + "-proof"
    let tagA = "dockair.invalid/" + project + ":restored"
    let tagB = "dockair.invalid/" + project + ":exported"
    for name in [worker, app] { try #require(baseline.containers[name] == nil) }
    for tag in [tagA, tagB] { try #require(!baseline.images.contains { $0.hasPrefix(tag + "|") }) }
    let directory = try temporaryDirectory()
    let context = directory + "/context"
    let fromPeer = directory + "/from-peer"
    let fromCompose = directory + "/from-compose"
    let socket = directory + "/docker.sock"
    let state = directory + "/state"
    let peerSocket = directory + "/peer.sock"
    let config = directory + "/docker-config"
    let file = directory + "/compose.yaml"
    for dir in [context, config + "/cli-plugins"] { try privateDirectory(dir) }
    for plugin in ["docker-buildx", "docker-compose"] {
        try FileManager.default.createSymbolicLink(
            atPath: config + "/cli-plugins/" + plugin, withDestinationPath: try executablePath(plugin))
    }
    var env = environment.filter { key, _ in
        !["DOCKER_", "DOCKAIR_", "COMPOSE_", "BUILDKIT_", "BUILDX_"].contains(where: key.hasPrefix)
    }
    env["DOCKER_CONFIG"] = config
    env["DOCKER_HOST"] = "unix://" + socket
    env["DOCKAIR_DEFAULT_NETWORK_ANCHOR"] = "0"
    let cli = ProcessRunner(binary: binary, environment: env)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: env)
    let apple = ProcessRunner(binary: try executablePath("container"))
    let gatewayArgs = ["--socket", socket, "--data-dir", state]
    var gatewayStarted = false
    var peer: BuildKitServer?

    func proof(_ data: Data, revision: String) throws -> UUID {
        let words = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace)
        try #require(
            words.count == 2 && words[0] == Substring(revision), "The built program returned the wrong revision")
        return try #require(UUID(uuidString: String(words[1])), "The built program did not return a UUID")
    }
    func checkout(_ revision: String, image: String, cache: String) throws {
        try Data(revision.utf8).write(to: URL(fileURLWithPath: context + "/revision"))
        let yaml = """
            services:
              app:
                image: \(image)
                network_mode: none
                pull_policy: never
                platform: linux/arm64
                build:
                  context: ./context
                  network: none
                  provenance: false
                  \(cache)
            """
        try Data(yaml.utf8).write(to: URL(fileURLWithPath: file))
    }
    func composeBuildAndRun(tag: String, revision: String) async throws -> UUID {
        _ = try await cli.checked(
            ["compose", "--socket", socket, "-p", project, "-f", file, "build"], timeout: .seconds(180))
        let output = try await docker.checked(
            [
                "run", "--rm", "--pull", "never", "--network", "none", "--label", owner + "=" + token, "--name", app,
                tag,
            ],
            timeout: .seconds(90))
        return try proof(output, revision: revision)
    }
    func buildOnPeer(_ output: String, revision: String, flags: [String]) async throws -> UUID {
        let path = directory + "/" + output
        _ = try await docker.checked(
            [
                "buildx", "build", "--builder", worker, "--platform", "linux/arm64", "--network", "none",
                "--provenance=false", "--output", "type=local,dest=" + path,
            ] + flags + [context], timeout: .seconds(180))
        return try proof(Data(contentsOf: URL(fileURLWithPath: path + "/proof")), revision: revision)
    }
    func cleanup() async throws {
        await peer?.stop()
        if gatewayStarted {
            if let item = try await runtime.containers().first(where: { $0["id"].string == app }) {
                try #require(item["configuration"]["labels"][owner].string == token)
                _ = try await docker.checked(["rm", "-f", "-v", app])
            }
            _ = try await cli.checked(["stop"] + gatewayArgs)
        }
        if let owned = try await runtime.containers().first(where: { $0["id"].string == worker }) {
            try #require(owned["configuration"]["labels"][owner].string == token)
            try await runtime.delete(worker, force: true)
        }
        let refs = try await runtime.imageReferenceNames()
        for tag in [tagA, tagB] where refs.contains(tag) {
            let snapshot = try await runtime.image(tag)
            try #require(imageVariant(snapshot)?["config"]["config"]["Labels"][owner].string == token)
            try await runtime.untagImage(tag)
        }
        if originalBuilder == "stopped", try await runtime.container("buildkit")["status"]["state"].string == "running"
        {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
        try #require(
            try await capturePhase2Profile(runtime) == baseline, "Native inventory changed; fixture: \(directory)")
    }

    do {
        // Each revision and compiled probe are unique to this run. Before import, the managed worker has
        // never executed revision A, and the peer has never executed revision B.
        try await compileLinuxProbes(
            """
            package main
            import ("bytes"; "fmt"; "os")
            func read(path string) []byte {
                data, err := os.ReadFile(path); if err != nil { panic(err) }; return data
            }
            func main() {
                if len(os.Args) == 1 { fmt.Print(string(read("/proof"))); return }
                data := bytes.Join([][]byte{read("/revision"), read("/proc/sys/kernel/random/uuid")}, []byte(" "))
                if err := os.WriteFile("/proof", data, 0644); err != nil { panic(err) }
            }
            """, directory: directory, context: context)
        let dockerfile = """
            FROM scratch AS generate
            COPY probe-arm64 /probe
            COPY revision /revision
            RUN ["/probe", "stamp"]
            FROM scratch
            LABEL \(owner)="\(token)"
            COPY --from=generate /probe /probe
            COPY --from=generate /proof /proof
            ENTRYPOINT ["/probe"]

            """
        try Data(dockerfile.utf8).write(to: URL(fileURLWithPath: context + "/Dockerfile"))
        _ = try await cli.checked(["start"] + gatewayArgs)
        gatewayStarted = true
        peer = try await startNativeCachePeer(
            worker: worker, owner: owner + "=" + token, image: pinnedBuilderImage, initImage: pinnedVminitImage,
            socket: peerSocket, apple: apple, runtime: runtime)
        _ = try await docker.checked([
            "buildx", "create", "--name", worker, "--driver", "remote", "unix://" + peerSocket,
        ])

        let firstRevision = token + "-A"
        let secondRevision = token + "-B"
        try checkout(firstRevision, image: tagA, cache: "cache_from: ['type=local,src=\(fromPeer)']")
        let seeded = try await buildOnPeer(
            "seeded", revision: firstRevision, flags: ["--cache-to", "type=local,dest=" + fromPeer + ",mode=max"])
        let restored = try await composeBuildAndRun(tag: tagA, revision: firstRevision)
        try #require(restored == seeded, "Managed Compose build re-executed the peer's exported RUN")

        try checkout(secondRevision, image: tagB, cache: "cache_to: ['type=local,dest=\(fromCompose),mode=max']")
        let exported = try await composeBuildAndRun(tag: tagB, revision: secondRevision)
        try #require(exported != seeded)
        let cacheIndex = try JSON.decode(Data(contentsOf: URL(fileURLWithPath: fromCompose + "/index.json")))
        let descriptor = try #require(cacheIndex["manifests"].array.first)
        try #require(validBuildKitDescriptor(descriptor))
        let imported = try await buildOnPeer(
            "imported", revision: secondRevision, flags: ["--cache-from", "type=local,src=" + fromCompose])
        try #require(imported == exported, "Separate worker re-executed the Compose build's exported RUN")
        let control = try await buildOnPeer("uncached", revision: secondRevision, flags: ["--no-cache"])
        try #require(control != exported && control != seeded, "Uncached RUN reused a previously baked UUID")
        print("compose-cache-import \(seeded) == \(restored); export \(exported) == \(imported); uncached \(control)")
        print("compose-cache-index \(descriptor["digest"].string)")
    } catch {
        do { try await cleanup() } catch { Issue.record("Compose cache cleanup failed: \(error)") }
        print("Retained Compose cache fixture at \(directory)")
        throw error
    }
    try await cleanup()
    try FileManager.default.removeItem(atPath: directory)
    print(
        "compose-build-cache-ok; restored \(baseline.images.count) native image references and the \(originalBuilder) builder"
    )
}
