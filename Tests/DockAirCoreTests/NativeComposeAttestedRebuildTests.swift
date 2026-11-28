import ContainerImagesServiceClient
import Foundation
import Testing

@testable import DockAirCore

private let attestedOwner = "com.dockair.tests.attested-rebuild"

private struct AttestedComposeImage {
    let index: String
    let manifest: String
    let configuration: String
    let provenance: String
}

/// Read the installed OCI graph by immutable digest independently of Docker inspect's public image identity.
private func inspectAttestedComposeImage(
    _ runtime: NativeRuntime, tag: String, token: String, maximum: Bool
) async throws -> AttestedComposeImage {
    func blob(_ descriptor: JSON) async throws -> JSON {
        let digest = descriptor["digest"].string
        try #require(digest.range(of: #"^sha256:[0-9a-f]{64}$"#, options: .regularExpression) != nil)
        let content: JSON? = try await RemoteContentStoreClient().get(digest: digest)
        return try #require(content, "missing OCI blob \(digest)")
    }
    let root = try await runtime.image(tag)["configuration"]["descriptor"]
    let manifests = try await blob(root)["manifests"].array
    try #require(manifests.count == 2)
    let runnable = try #require(manifests.first { variantPlatform($0) == "linux/arm64" })
    let ref = try #require(manifests.first { variantPlatform($0) == "unknown/unknown" })
    let digest = runnable["digest"].string
    let annotations = ref["annotations"]
    try #require(annotations["vnd.docker.reference.type"].string == "attestation-manifest")
    try #require(annotations["vnd.docker.reference.digest"].string == digest)
    let config = try await blob(runnable)["config"]
    let labels = try await blob(config)["config"]["Labels"]
    try #require(labels[attestedOwner].string == token)
    let layers = try await blob(ref)["layers"].array
    try #require(layers.count == 1)
    let layer = try #require(layers.first)
    try #require(layer["mediaType"].string == "application/vnd.in-toto+json")
    let statement = try await blob(layer)
    try #require(statement["predicateType"].string.hasPrefix("https://slsa.dev/provenance/"))
    try #require(statement["subject"].array.contains { "sha256:" + $0["digest"]["sha256"].string == digest })
    let predicate = statement["predicate"]
    let v1Steps = predicate["buildDefinition"]["internalParameters"]["buildConfig"]["llbDefinition"].array
    let v0Steps = predicate["buildConfig"]["llbDefinition"].array
    try #require((!v1Steps.isEmpty || !v0Steps.isEmpty) == maximum, "unexpected provenance detail level")
    return AttestedComposeImage(
        index: root["digest"].string, manifest: digest, configuration: config["digest"].string,
        provenance: layer["digest"].string)
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_ATTESTED_REBUILD"] == "1"))
func nativeDockAirComposeAttestedRebuildIdentity() async throws {
    try #require(ProcessInfo.processInfo.environment["DOCKAIR_INIT_IMAGE"] == nil, "use the stock Apple guest")
    let runtime = try await NativeRuntime()
    let baseline = try await capturePhase2Profile(runtime)
    let builder = try #require(baseline.containers["buildkit"])
    try #require(["running", "stopped"].contains(builder))
    let builderConfig = try await runtime.container("buildkit")["configuration"]
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let token = String(newID().prefix(16))
    let project = "attested-" + token
    let tag = "dockair.invalid/" + project + ":dev"
    try #require(!baseline.images.contains { $0.hasPrefix(tag + "|") })
    let directory = try temporaryDirectory()
    let context = directory + "/context"
    let socket = directory + "/docker.sock"
    let file = directory + "/compose.yaml"
    let name = project + "-app-1"
    try privateDirectory(context)
    func write(_ string: String, _ path: String) throws {
        try Data(string.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
    }
    let firstBytes = newID()
    let lastBytes = newID()
    try write(firstBytes, context + "/payload")
    let probe = """
        package main
        import ("fmt"; "os"; "strings"; "time")
        func read(path string) string {
            b, err := os.ReadFile(path); if err != nil { panic(err) }; return strings.TrimSpace(string(b))
        }
        func main() {
            fmt.Println(read("/payload"), read("/proc/sys/kernel/random/boot_id"))
            if len(os.Args) == 1 { for { time.Sleep(time.Hour) } }
        }
        """
    try await compileLinuxProbes(probe, directory: directory, context: context)
    try write(
        "FROM scratch\nCOPY probe-arm64 /probe\nCOPY payload /payload\nLABEL \(attestedOwner)=\(token)\nENTRYPOINT [\"/probe\"]\n",
        context + "/Dockerfile")
    func composeFile(_ mode: String) throws {
        try write(
            """
            services:
              app:
                image: \(tag)
                platform: linux/arm64
                network_mode: none
                mem_limit: 256m
                pull_policy: never
                build:
                  context: ./context
                  network: none
                  args:
                    SOURCE_DATE_EPOCH: "1700000000"
                  provenance: mode=\(mode)

            """, file)
    }
    try composeFile("min")
    let docker = try isolatedBuildxClient(directory: directory, socket: socket)
    let clientConfig = directory + "/docker-config"
    try write(#"{"auths":{"dockair.invalid":{}}}"#, clientConfig + "/config.json")
    try FileManager.default.createSymbolicLink(
        atPath: clientConfig + "/cli-plugins/docker-compose", withDestinationPath: try executablePath("docker-compose"))
    var env = (docker.environment ?? [:]).filter { !$0.key.hasPrefix("DOCKAIR_") && !$0.key.hasPrefix("COMPOSE_") }
    env["DOCKAIR_DEFAULT_NETWORK_ANCHOR"] = "0"
    let cli = ProcessRunner(binary: binary, environment: env)
    let endpoint = ["--socket", socket, "--data-dir", directory + "/state"]
    let compose = ["compose", "--socket", socket, "-f", file, "-p", project]
    func build(_ expected: String, maximum: Bool) async throws -> (
        image: AttestedComposeImage, id: String, boot: String
    ) {
        let r = try await cli.run(compose + ["up", "-d", "--build"], timeout: .seconds(180))
        try #require(r.code == 0, "\(String(decoding: r.stdout + r.stderr, as: UTF8.self))")
        let image = try await inspectAttestedComposeImage(runtime, tag: tag, token: token, maximum: maximum)
        let detail = try #require(try JSON.decode(await docker.checked(["inspect", name])).array.first)
        try #require(
            detail["Config"]["Labels"]["com.dockair.compose.project"].string == project
                && detail["State"]["Running"].bool)
        let id = detail["Id"].string
        try #require(!id.isEmpty)
        let actual = try await docker.checked(["exec", id, "/probe", "read"])
        let parts = String(decoding: actual, as: UTF8.self).split(whereSeparator: \.isWhitespace).map(String.init)
        try #require(parts.count == 2 && parts[0] == expected && UUID(uuidString: parts[1]) != nil)
        let logs = try await docker.checked(["logs", id])
        try #require(
            String(decoding: logs, as: UTF8.self).split(whereSeparator: \.isWhitespace).map(String.init) == parts)
        print(
            "Attested up: index \(image.index), runnable \(image.manifest), provenance \(image.provenance), container \(id), boot \(parts[1])"
        )
        return (image, id, parts[1])
    }
    func cleanup() async throws {
        var failures: [String] = []
        if FileManager.default.fileExists(atPath: socket) {
            do { _ = try await cli.checked(compose + ["down"], timeout: .seconds(90)) } catch {
                failures.append("compose down: \(error)")
                if let bytes = try? await docker.checked(["inspect", name]),
                    let guest = try? JSON.decode(bytes).array.first,
                    guest["Config"]["Labels"]["com.dockair.compose.project"].string == project,
                    guest["Config"]["Labels"]["com.dockair.compose.service"].string == "app"
                {
                    _ = try? await docker.checked(["rm", "-f", guest["Id"].string])
                }
            }
            do { _ = try await cli.checked(["stop"] + endpoint) } catch { failures.append("gateway stop: \(error)") }
        }
        for row in try await runtime.images() {
            let ref = row["buildReference"].string
            let digest = row["configuration"]["descriptor"]["digest"].string
            guard ref == tag || ref == "untagged@" + digest,
                !baseline.images.contains(try phase2ImageIdentity(image: row)),
                imageVariant(row)?["config"]["config"]["Labels"][attestedOwner].string == token
            else { continue }
            try await runtime.untagImage(ref)
        }
        if builder == "stopped", containerState(try await runtime.container("buildkit")) == "running" {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
        try #require(try await runtime.container("buildkit")["configuration"] == builderConfig)
        try #require(
            try await capturePhase2Profile(runtime) == baseline && failures.isEmpty, "\(directory): \(failures)")
    }
    do {
        _ = try await cli.checked(["start"] + endpoint)
        let about = try JSON.decode(await docker.checked(["info", "--format", "{{json .}}"]))
        try #require(about["OperatingSystem"].string == "DockAir on macOS")
        let worker = try await docker.checked(["buildx", "inspect", "--bootstrap"], timeout: .seconds(90))
        let lines = String(decoding: worker, as: UTF8.self).split(separator: "\n").map {
            $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        try #require(lines.contains("Driver: docker"))
        let first = try await build(firstBytes, maximum: false)
        try composeFile("max")
        let detailed = try await build(firstBytes, maximum: true)
        try #require(first.image.index != detailed.image.index && first.image.provenance != detailed.image.provenance)
        try #require(
            first.image.manifest == detailed.image.manifest && first.image.configuration == detailed.image.configuration
        )
        try #require(first.id == detailed.id && first.boot == detailed.boot)
        let repeated = try await build(firstBytes, maximum: true)
        try #require(
            detailed.image.manifest == repeated.image.manifest && repeated.id == first.id && repeated.boot == first.boot
        )
        try write(lastBytes, context + "/payload")
        let replaced = try await build(lastBytes, maximum: true)
        try #require(
            repeated.image.manifest != replaced.image.manifest
                && repeated.image.configuration != replaced.image.configuration)
        try #require(replaced.id != repeated.id && replaced.boot != repeated.boot)
        let all = try await docker.checked([
            "ps", "-aq", "--no-trunc", "--filter", "label=com.dockair.compose.project=" + project,
        ])
        try #require(
            String(decoding: all, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == replaced.id)
    } catch {
        do { try await cleanup() } catch { Issue.record("Attested Compose cleanup failed: \(error)") }
        print("Attested Compose diagnostics: " + directory)
        throw error
    }
    try await cleanup()
    try FileManager.default.removeItem(atPath: directory)
    print(
        "Attested Compose restored \(baseline.images.count) image references, worker \(builder) and original native inventory"
    )
}
