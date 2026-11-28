import CryptoKit
import Foundation
import Testing

@testable import DockAirCore

/// The registry survives both Apple workers. Their root disks, BuildKit caches and sockets never overlap.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILDX_REGISTRY_CACHE"] == "1"))
func nativeBuildxImportsRegistryCacheOnFreshWorker() async throws {
    let root = try temporaryDirectory()
    let context = root + "/context"
    let publicAssets = root + "/worker"
    let serverAssets = root + "/registry"
    let config = root + "/docker"
    var retain = false
    defer { if !retain { try? FileManager.default.removeItem(atPath: root) } }
    for dir in [context, publicAssets, serverAssets, config + "/cli-plugins"] { try privateDirectory(dir) }
    try await compileBuildxRegistryFixture(at: serverAssets + "/registry")
    let label = "test.dockair.buildx-owner"
    let token = String(newID().prefix(12))
    let network = "dacache-" + token
    let registry = network + "-registry"
    let first = network + "-first"
    let fresh = network + "-fresh"
    let password = newID()
    try Data(password.utf8).write(to: URL(fileURLWithPath: serverAssets + "/password"))
    try await prepareRegistryCacheContext(root: root, context: context, token: token)
    try FileManager.default.createSymbolicLink(
        atPath: config + "/cli-plugins/docker-buildx", withDestinationPath: try executablePath("docker-buildx"))
    var env = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("BUILDX_") && !$0.key.hasPrefix("BUILDKIT_")
    }
    env["DOCKER_CONFIG"] = config
    env["DOCKER_HOST"] = "unix://" + root + "/unused.sock"
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: env)
    let apple = ProcessRunner(binary: try executablePath("container"))
    let runtime = try await NativeRuntime()
    let base = "ghcr.io/apple/container-builder-shim/builder:0.13.3"
    let initImage = env["DOCKAIR_INIT_IMAGE"] ?? "ghcr.io/apple/containerization/vminit:0.54.0"
    for ref in [base, initImage] { _ = try await runtime.image(ref) }
    let baseline = try await capturePhase2Profile(runtime)
    try #require(!baseline.networks.contains(network))
    for name in [registry, first, fresh] { try #require(baseline.containers[name] == nil) }
    var transport: BuildKitServer?

    func removeOwned(_ name: String) async throws {
        if let item = try await runtime.containers().first(where: { $0["id"].string == name }) {
            try #require(item["configuration"]["labels"][label].string == token)
            try await runtime.delete(name, force: true)
        }
    }
    func cleanup() async throws {
        await transport?.stop()
        for name in [first, fresh, registry] { try await removeOwned(name) }
        if let net = try await runtime.networks().first(where: { $0["id"].string == network }) {
            try #require(net["configuration"]["labels"][label].string == token)
            try await runtime.deleteNetwork(network)
        }
        try #require(try await capturePhase2Profile(runtime) == baseline, "native inventory changed")
    }
    func start(_ name: String, assets: String, script: String, buildkit: Bool) async throws -> String {
        let args =
            [
                "run", "--detach", "--name", name, "--platform", "linux/arm64", "--network", network,
                "--label", label + "=" + token, "--memory", buildkit ? "1g" : "256m", "--cpus", buildkit ? "2" : "1",
                "--mount", "type=bind,source=" + assets + ",target=/fixture,readonly", "--tmpfs", "/run",
                "--init-image", initImage,
            ] + (buildkit ? ["--cap-add", "ALL"] : []) + ["--entrypoint", "/bin/sh", base, "-ec", script]
        _ = try await apple.checked(args, timeout: .seconds(120))
        let native = try await runtime.container(name)
        try #require(native["configuration"]["labels"][label].string == token)
        let attachments = native["status"]["networks"].array
        try #require(attachments.count == 1 && attachments[0]["network"].string == network)
        return try #require(attachments[0]["ipv4Address"].string.split(separator: "/").first.map(String.init))
    }
    func startWorker(_ name: String) async throws {
        _ = try await start(name, assets: publicAssets, script: registryCacheWorker, buildkit: true)
        let deadline = ContinuousClock.now + .seconds(40)
        while true {
            do {
                try await checkBuildKit(runtime, worker: name)
                break
            } catch {
                guard ContinuousClock.now < deadline, containerState(try await runtime.container(name)) == "running"
                else { throw error }
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        let socket = root + "/" + name + ".sock"
        transport = try await BuildKitServer.start(runtime: runtime, socket: socket, worker: name)
        _ = try await docker.checked(["buildx", "create", "--name", name, "--driver", "remote", "unix://" + socket])
    }
    do {
        try await runtime.createNetwork(name: network, internalOnly: true, subnet: "", labels: [label: token])
        let ip = try await start(registry, assets: serverAssets, script: registryCacheListener, buildkit: false)
        try await createBuildxRegistryCertificate(
            certificate: serverAssets + "/registry.crt", key: serverAssets + "/registry.key", ip: ip)
        try FileManager.default.copyItem(atPath: serverAssets + "/registry.crt", toPath: publicAssets + "/ca.crt")
        try Data(ip.utf8).write(to: URL(fileURLWithPath: serverAssets + "/address"))
        let authority = String(
            decoding: try await apple.checked(
                [
                    "exec", registry, "/bin/sh", "-ec",
                    "while ! test -s /run/registry.address; do sleep 0.1; done; cat /run/registry.address",
                ], timeout: .seconds(15)), as: UTF8.self
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(authority.hasPrefix(ip + ":") && UInt16(authority.split(separator: ":").last ?? "") != nil)
        try Data(
            """
            [registry."\(authority)"]
              http = false
              insecure = false
              ca = ["/fixture/ca.crt"]

            """.utf8
        ).write(to: URL(fileURLWithPath: publicAssets + "/buildkitd.toml"))
        let repository = "dockair/cache-" + token
        let ref = authority + "/" + repository + ":build"
        func request(_ path: String, authorized: Bool = true) async throws -> (String, Data) {
            let output = try await apple.checked(
                [
                    "exec", registry, "/bin/sh", "-ec", registryCacheRequest, "fetch", authority, ip,
                    "/v2/" + repository + "/" + path,
                    authorized ? "auth" : "anonymous",
                ], timeout: .seconds(15))
            let split = try #require(output.range(of: Data("\r\n\r\n".utf8)))
            return (String(decoding: output[..<split.lowerBound], as: UTF8.self), Data(output[split.upperBound...]))
        }
        func build(_ worker: String, _ destination: String, _ options: [String]) async throws -> CommandResult {
            try await docker.run(
                [
                    "buildx", "build", "--builder", worker, "--platform", "linux/arm64", "--network", "none",
                    "--progress", "plain", "--provenance=false", "--output",
                    "type=local,dest=" + root + "/" + destination,
                ] + options + [context], timeout: .seconds(120))
        }
        func proof(_ worker: String, _ destination: String, _ options: [String], revision: String) async throws -> UUID
        {
            let result = try await build(worker, destination, options)
            guard result.code == 0 else {
                throw APIError(
                    502, "registry cache \(destination): " + String(decoding: result.stderr.suffix(4096), as: UTF8.self)
                )
            }
            let text = try String(contentsOfFile: root + "/" + destination + "/proof", encoding: .utf8)
            let parts = text.split(whereSeparator: \.isWhitespace)
            try #require(parts.count == 2 && parts[0] == revision)
            return try #require(UUID(uuidString: String(parts[1])))
        }
        func setBuildxCredentials(_ secret: String) throws {
            let credentials = Data(("fixture:" + secret).utf8).base64EncodedString()
            try JSON.object(["auths": .object([authority: ["auth": .string(credentials)]])]).data()
                .write(to: URL(fileURLWithPath: config + "/config.json"))
        }
        try #require(try await request("manifests/build", authorized: false).0.contains(" 401 "))
        try setBuildxCredentials("invalid-" + token)
        try await startWorker(first)
        let export = ["--cache-to", "type=registry,ref=" + ref + ",mode=max"]
        let denied = try await build(first, "denied", export)
        try #require(
            denied.code != 0 && String(decoding: denied.stderr, as: UTF8.self).lowercased().contains("unauthorized"))
        try #require(try await request("manifests/build").0.contains(" 404 "))
        try setBuildxCredentials(password)
        let original = try await proof(first, "export", export, revision: token)
        let (headers, manifestBytes) = try await request("manifests/build")
        let digest = "sha256:" + SHA256.hash(data: manifestBytes).map { String(format: "%02x", $0) }.joined()
        let manifest = try JSON.decode(manifestBytes)
        let cacheConfig = manifest["config"]
        try #require(headers.contains(" 200 ") && headers.lowercased().contains("docker-content-digest: " + digest))
        try #require(cacheConfig["mediaType"].string == "application/vnd.buildkit.cacheconfig.v0")
        try #require(!manifest["layers"].array.isEmpty)
        let (configHeaders, configBytes) = try await request("blobs/" + cacheConfig["digest"].string)
        try #require(configHeaders.contains(" 200 ") && configBytes.count == cacheConfig["size"].int)
        try #require(
            cacheConfig["digest"].string == "sha256:"
                + SHA256.hash(data: configBytes).map { String(format: "%02x", $0) }.joined())
        let records = try JSON.decode(configBytes)["records"].array
        try #require(!records.isEmpty)
        let imageContext = root + "/private-image"
        try privateDirectory(imageContext)
        let dockerfile = URL(fileURLWithPath: imageContext + "/Dockerfile")
        let marker = Data(newID().utf8)
        let source = URL(fileURLWithPath: imageContext + "/marker")
        try marker.write(to: source)
        try Data("FROM scratch\nCOPY marker /from-registry\n".utf8).write(to: dockerfile)
        let baseRef = authority + "/" + repository + ":private-base"
        _ = try await docker.checked(
            ["buildx", "build", "--builder", first, "--provenance=false", "--push", "-t", baseRef, imageContext],
            timeout: .seconds(120))
        let (baseHeaders, baseManifest) = try await request("manifests/private-base")
        try #require(baseHeaders.contains(" 200 "))
        let layers = try JSON.decode(baseManifest)["layers"].array
        try #require(layers.count == 1)
        let layerDigest = layers[0]["digest"].string
        try #require(layerDigest.hasPrefix("sha256:"))
        try FileManager.default.removeItem(at: source)
        try Data("FROM \(baseRef)\n".utf8).write(to: dockerfile)
        await transport?.stop()
        transport = nil
        try await removeOwned(first)
        let remaining = try await runtime.containers().map { $0["id"].string }
        try #require(!remaining.contains(first))
        try await startWorker(fresh)
        let pull = [
            "buildx", "build", "--builder", fresh, "--pull", "--network=none", "--output",
            "type=local,dest=" + root + "/from-https", imageContext,
        ]
        let readLog = ["exec", registry, "cat", "/run/registry.reads"]
        let priorReads = try await apple.checked(readLog)
        try setBuildxCredentials("invalid-" + token)
        let unauthorized = try await docker.run(pull, timeout: .seconds(120))
        let reason = String(decoding: unauthorized.stderr, as: UTF8.self).lowercased()
        try #require(unauthorized.code != 0 && (reason.contains("401") || reason.contains("unauthorized")))
        try setBuildxCredentials(password)
        _ = try await docker.checked(pull, timeout: .seconds(120))
        try #require(try Data(contentsOf: URL(fileURLWithPath: root + "/from-https/from-registry")) == marker)
        let reads = try await apple.checked(readLog)
        try #require(reads.starts(with: priorReads))
        let layerRequest = "GET true /v2/" + repository + "/blobs/" + layerDigest
        let newReads = String(decoding: reads.dropFirst(priorReads.count), as: UTF8.self).split(separator: "\n")
        try #require(newReads.contains(Substring(layerRequest)))
        print("The fresh worker rejected an invalid credential, then fetched private layer \(layerDigest) over TLS.")
        let importArgs = ["--cache-from", "type=registry,ref=" + ref]
        let restored = try await proof(fresh, "restored", importArgs, revision: token)
        try #require(original == restored, "fresh BuildKit worker re-executed the exported RUN")
        let uncached = try await proof(fresh, "uncached", ["--no-cache"], revision: token)
        try #require(uncached != original)
        let revision = token + "-edited"
        try Data(revision.utf8).write(to: URL(fileURLWithPath: context + "/revision"))
        let edited = try await proof(fresh, "edited", importArgs, revision: revision)
        try #require(edited != original && edited != uncached)
        print(
            "Verified authenticated TLS registry cache \(digest), \(records.count) records, \(manifest["layers"].array.count) layers."
        )
        print(
            "Deleted source worker. First \(original), fresh import \(restored), no-cache \(uncached), edited input \(edited)."
        )
        try await cleanup()
        print(
            "Restored native inventory: \(baseline.containers.count) containers, \(baseline.networks.count) networks, \(baseline.volumes.count) volumes, \(baseline.images.count) image refs/digests."
        )
    } catch {
        do { try await cleanup() } catch {
            retain = true
            Issue.record("Registry cache cleanup failed: \(error); retained \(root)")
        }
        throw error
    }
}

private func prepareRegistryCacheContext(root: String, context: String, token: String) async throws {
    try await compileLinuxProbes(
        """
        package main
        import ("os"; "bytes")
        func main() {
            uuid, err := os.ReadFile("/proc/sys/kernel/random/uuid"); if err != nil { panic(err) }
            revision, err := os.ReadFile("/revision"); if err != nil { panic(err) }
            if err := os.WriteFile("/proof", bytes.Join([][]byte{revision, uuid}, []byte(" ")), 0644); err != nil { panic(err) }
        }
        """, directory: root, context: context)
    try Data(
        """
        FROM scratch AS generate
        COPY probe-arm64 /probe
        COPY revision /revision
        RUN ["/probe"]
        FROM scratch
        COPY --from=generate /proof /proof

        """.utf8
    ).write(to: URL(fileURLWithPath: context + "/Dockerfile"))
    try Data(token.utf8).write(to: URL(fileURLWithPath: context + "/revision"))
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DOCKER_DRIVER_REGISTRY_CACHE"] == "1"))
func nativeDockerDriverImportsAndExportsRegistryCache() async throws {
    let root = try temporaryDirectory()
    let context = root + "/context"
    try privateDirectory(context)
    let token = String(newID().prefix(20))
    let worker = "dockair-cache-peer-" + token
    let label = "test.dockair.buildx-owner"
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? repo.appendingPathComponent("bin/dockair").path
    let script = repo.appendingPathComponent("scripts/verify-buildx-registry-push.py").path
    let apple = ProcessRunner(binary: try executablePath("container"))
    let runtime = try await NativeRuntime()
    let image = "ghcr.io/apple/container-builder-shim/builder:0.13.3"
    let initImage =
        ProcessInfo.processInfo.environment["DOCKAIR_INIT_IMAGE"] ?? "ghcr.io/apple/containerization/vminit:0.54.0"
    for ref in [image, initImage] { _ = try await runtime.image(ref) }
    let baseline = try await capturePhase2Profile(runtime)
    let original = try #require(baseline.containers["buildkit"])
    try #require(["running", "stopped"].contains(original) && baseline.containers[worker] == nil)
    var server: BuildKitServer?
    func cleanup() async throws {
        await server?.stop()
        if let item = try await runtime.containers().first(where: { $0["id"].string == worker }) {
            try #require(item["configuration"]["labels"][label].string == token)
            try await runtime.delete(worker, force: true)
        }
        if original == "stopped", try await runtime.container("buildkit")["status"]["state"].string == "running" {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
        try #require(try await capturePhase2Profile(runtime) == baseline)
    }
    do {
        try await prepareRegistryCacheContext(root: root, context: context, token: token)
        let socket = root + "/peer.sock"
        server = try await startNativeCachePeer(
            worker: worker, owner: label + "=" + token, image: image, initImage: initImage, socket: socket,
            apple: apple, runtime: runtime)
        let python = ProcessRunner(
            binary: try executablePath("python3"), environment: ProcessInfo.processInfo.environment)
        let result = try await python.checked(
            [script, root, token, binary, "--cache-worker", socket], timeout: .seconds(300))
        print(String(decoding: result, as: UTF8.self))
        try await cleanup()
        print(
            "Docker-driver registry cache cleanup restored \(baseline.images.count) exact image references and the original builder state."
        )
    } catch {
        do { try await cleanup() } catch { Issue.record("Docker driver registry cache cleanup failed: \(error)") }
        print("Retained registry cache fixture at " + root)
        throw error
    }
    try FileManager.default.removeItem(atPath: root)
}

/// An independently owned BuildKit cache on a fresh guest root disk, with no network attached.
func startNativeCachePeer(
    worker: String, owner: String, image: String, initImage: String, socket: String,
    apple: ProcessRunner, runtime: NativeRuntime, daemonEntitlements: [String] = []
) async throws -> BuildKitServer {
    _ = try await apple.checked(
        [
            "run", "--detach", "--name", worker, "--platform", "linux/arm64", "--network", "none",
            "--label", owner, "--cpus", "2", "--memory", "1g", "--cap-add", "ALL", "--tmpfs", "/run",
            "--init-image", initImage, "--entrypoint", "buildkitd", image,
            "--addr", "unix:///run/buildkit/buildkitd.sock", "--root", "/tmp/cache", "--oci-worker=true",
            "--containerd-worker=false", "--oci-worker-snapshotter=native", "--oci-worker-net=host",
        ] + daemonEntitlements.flatMap { ["--allow-insecure-entitlement", $0] }, timeout: .seconds(120))
    let deadline = ContinuousClock.now + .seconds(40)
    while true {
        do {
            try await checkBuildKit(runtime, worker: worker)
            break
        } catch {
            guard ContinuousClock.now < deadline, containerState(try await runtime.container(worker)) == "running"
            else {
                throw error
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }
    return try await BuildKitServer.start(runtime: runtime, socket: socket, worker: worker)
}

private let registryCacheListener = #"""
    while ! test -s /fixture/address; do sleep 0.1; done
    export DOCKAIR_FIXTURE_PASSWORD="$(cat /fixture/password)" DOCKAIR_FIXTURE_REQUESTS=/run/registry.requests
    export DOCKAIR_FIXTURE_PRIVATE_TLS_IP="$(cat /fixture/address)" DOCKAIR_FIXTURE_READ_LOG=/run/registry.reads
    exec /fixture/registry /fixture/registry.crt /fixture/registry.key basic >/run/registry.address
    """#

private let registryCacheWorker = #"""
    exec buildkitd --config /fixture/buildkitd.toml --addr unix:///run/buildkit/buildkitd.sock --root /tmp/cache \
      --oci-worker=true --containerd-worker=false --oci-worker-snapshotter=native --oci-worker-net=host
    """#

private let registryCacheRequest = #"""
    {
      printf 'GET %s HTTP/1.0\r\nHost: %s\r\n' "$3" "$1"
      if test "$4" = auth; then
        value=$(printf 'fixture:%s' "$(cat /fixture/password)" | base64 | tr -d '\n')
        printf 'Authorization: Basic %s\r\n' "$value"
      fi
      printf 'Accept: application/vnd.oci.image.manifest.v1+json, application/octet-stream\r\n\r\n'
    } | openssl s_client -quiet -verify_return_error -verify_ip "$2" -CAfile /fixture/registry.crt -connect "$1"
    """#
