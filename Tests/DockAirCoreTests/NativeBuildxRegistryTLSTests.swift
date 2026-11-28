import CryptoKit
import Foundation
import Testing

@testable import DockAirCore

/// Both registry authorities point at one TLS listener inside a networkless stock worker.
/// A distinct CA for each authority tests certificate verification without changing system trust.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILDX_REGISTRY_TLS"] == "1"))
func nativeBuildxPublishesWithWorkerScopedRegistryTLS() async throws {
    let directory = try temporaryDirectory()
    let vmAssets = directory + "/guest"
    let context = directory + "/context"
    let config = directory + "/docker"
    var retain = false
    defer {
        if retain {
            print("TLS registry worker fixture retained at " + directory)
        } else {
            try? FileManager.default.removeItem(atPath: directory)
        }
    }
    for path in [vmAssets, context, config + "/cli-plugins"] { try privateDirectory(path) }
    try await compileBuildxRegistryFixture(at: vmAssets + "/registry")
    try await createBuildxRegistryCertificate(
        certificate: vmAssets + "/registry.crt", key: vmAssets + "/registry.key", ip: "127.0.0.1")
    try await createBuildxRegistryCertificate(
        certificate: vmAssets + "/untrusted.crt", key: directory + "/unused.key", ip: "127.0.0.1")
    let token = String(newID().prefix(16))
    let worker = "dockair-push-tls-" + token
    let label = "test.dockair.buildx-owner"
    let password = newID()
    try Data(password.utf8).write(to: URL(fileURLWithPath: vmAssets + "/password"))
    try Data(token.utf8).write(to: URL(fileURLWithPath: context + "/proof.txt"))
    try Data("FROM scratch\nCOPY proof.txt /proof.txt\n".utf8).write(to: URL(fileURLWithPath: context + "/Dockerfile"))
    try FileManager.default.createSymbolicLink(
        atPath: config + "/cli-plugins/docker-buildx", withDestinationPath: try executablePath("docker-buildx"))
    var env = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("BUILDX_") && !$0.key.hasPrefix("BUILDKIT_")
    }
    env["DOCKER_CONFIG"] = config
    env["DOCKER_HOST"] = "unix://" + directory + "/unused.sock"
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: env)
    let apple = ProcessRunner(binary: try executablePath("container"))
    let runtime = try await NativeRuntime()
    let shim = "ghcr.io/apple/container-builder-shim/builder:0.13.3"
    let initImage = env["DOCKAIR_INIT_IMAGE"] ?? "ghcr.io/apple/containerization/vminit:0.54.0"
    for ref in [shim, initImage] { _ = try await runtime.image(ref) }
    let baseline = try await capturePhase2Profile(runtime)
    try #require(baseline.containers[worker] == nil)
    var server: BuildKitServer?
    func cleanup() async throws {
        await server?.stop()
        if let row = try await runtime.containers().first(where: { $0["id"].string == worker }) {
            try #require(row["configuration"]["labels"][label].string == token)
            try await runtime.delete(worker, force: true)
        }
        try #require(try await capturePhase2Profile(runtime) == baseline)
    }
    do {
        _ = try await apple.checked(
            [
                "run", "--detach", "--name", worker, "--platform", "linux/arm64", "--network", "none",
                "--label", label + "=" + token, "--cpus", "2", "--memory", "1g", "--cap-add", "ALL", "--tmpfs", "/run",
                "--mount", "type=bind,source=" + vmAssets + ",target=/fixture,readonly", "--init-image", initImage,
                "--entrypoint", "/bin/sh", shim, "-ec", tlsRegistryWorker,
            ], timeout: .seconds(120))
        let started = try await runtime.container(worker)
        try #require(
            started["configuration"]["labels"][label].string == token && started["status"]["networks"].array.isEmpty)
        let deadline = ContinuousClock.now + .seconds(40)
        while true {
            do {
                try await checkBuildKit(runtime, worker: worker)
                break
            } catch {
                guard ContinuousClock.now < deadline, containerState(try await runtime.container(worker)) == "running"
                else { throw error }
                try await Task.sleep(for: .milliseconds(250))
            }
        }
        let address = String(
            decoding: try await apple.checked(["exec", worker, "cat", "/run/registry.address"]), as: UTF8.self
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let port = try #require(UInt16(address.components(separatedBy: ":").last ?? ""))
        try #require(address == "127.0.0.1:\(port)" && port > 0)
        let wrong = "localhost:\(port)"
        let credentials = Data(("fixture:" + password).utf8).base64EncodedString()
        let auth: JSON = [
            "auths": .object([address: ["auth": .string(credentials)], wrong: ["auth": .string(credentials)]])
        ]
        try auth.data().write(to: URL(fileURLWithPath: config + "/config.json"))
        let socket = directory + "/buildkit.sock"
        server = try await BuildKitServer.start(runtime: runtime, socket: socket, worker: worker)
        _ = try await docker.checked(["buildx", "create", "--name", worker, "--driver", "remote", "unix://" + socket])
        let repo = "dockair/tls-" + token
        let metadata = directory + "/metadata.json"
        let args = [
            "buildx", "build", "--builder", worker, "--platform", "linux/arm64", "--network", "none",
            "--progress", "plain", "--provenance=false", "--push", "--metadata-file", metadata, "-t",
        ]
        func fetch(_ tag: String) async throws -> (String, Data) {
            let response = try await apple.checked([
                "exec", worker, "/bin/sh", "-ec", tlsManifestRequest, "read-manifest", address, repo, tag,
            ])
            let split = try #require(response.range(of: Data("\r\n\r\n".utf8)))
            return (String(decoding: response[..<split.lowerBound], as: UTF8.self), Data(response[split.upperBound...]))
        }
        let denied = try await docker.run(args + [wrong + "/" + repo + ":rejected", context], timeout: .seconds(120))
        let reason = String(decoding: denied.stderr, as: UTF8.self)
        try #require(denied.code != 0 && reason.contains("certificate signed by unknown authority"), "\(reason)")
        let missing = try await fetch("rejected")
        try #require(missing.0.hasPrefix("HTTP/1.0 404") || missing.0.hasPrefix("HTTP/1.1 404"))
        _ = try await docker.checked(args + [address + "/" + repo + ":accepted", context], timeout: .seconds(120))
        let remote = try await fetch("accepted")
        try #require(remote.0.hasPrefix("HTTP/1.0 200") || remote.0.hasPrefix("HTTP/1.1 200"))
        let digest = "sha256:" + SHA256.hash(data: remote.1).map { String(format: "%02x", $0) }.joined()
        let response = try JSON.decode(Data(contentsOf: URL(fileURLWithPath: metadata)))
        let manifest = try JSON.decode(remote.1)
        try #require(response["containerimage.digest"].string == digest && !manifest["layers"].array.isEmpty)
        try #require(remote.0.lowercased().contains("docker-content-digest: " + digest))
        print("Buildx verified registry TLS: wrong CA refused and tag absent; trusted manifest bytes matched \(digest)")
    } catch {
        do { try await cleanup() } catch {
            retain = true
            Issue.record("TLS registry worker cleanup failed: \(error)")
        }
        throw error
    }
    do { try await cleanup() } catch {
        retain = true
        throw error
    }
}

func compileBuildxRegistryFixture(at binary: String) async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let source = root.appendingPathComponent("scripts/tests/fixtures/registry-credentials").path
    var goEnv = ProcessInfo.processInfo.environment
    goEnv.merge([
        "GOOS": "linux", "GOARCH": "arm64", "CGO_ENABLED": "0", "GOENV": "off", "GOFLAGS": "",
        "GOPROXY": "off", "GOTOOLCHAIN": "local", "GOWORK": "off",
    ]) { _, new in new }
    _ = try await ProcessRunner(binary: try executablePath("go"), environment: goEnv).checked(
        ["-C", source, "build", "-mod=readonly", "-trimpath", "-o", binary, "."], timeout: .seconds(120)
    )
}

func createBuildxRegistryCertificate(certificate: String, key: String, ip: String) async throws {
    let state = certificate + ".ca"
    try privateDirectory(state)
    try Data().write(to: URL(fileURLWithPath: state + "/index"))
    try Data("01\n".utf8).write(to: URL(fileURLWithPath: state + "/serial"))
    let certConfig = """
        [req]
        prompt=no
        distinguished_name=dn
        x509_extensions=ext
        [dn]
        CN=localhost
        [ext]
        subjectAltName=DNS:localhost,IP:\(ip)
        basicConstraints=critical,CA:TRUE
        keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign
        extendedKeyUsage=serverAuth
        [ca]
        default_ca=fixture
        [fixture]
        database=\(state)/index
        serial=\(state)/serial
        new_certs_dir=\(state)
        default_days=1
        default_md=sha256
        policy=identity
        x509_extensions=ext
        [identity]
        commonName=supplied
        """
    let certFile = certificate + ".conf"
    try Data(certConfig.utf8).write(to: URL(fileURLWithPath: certFile))
    let ssl = ProcessRunner(binary: try executablePath("openssl"))
    _ = try await ssl.checked([
        "req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", certFile,
        "-keyout", key, "-out", state + "/request",
    ])
    // A newly booted VZ clock can trail the Mac by a few seconds.
    let utc = DateFormatter()
    utc.locale = Locale(identifier: "en_US_POSIX")
    utc.timeZone = TimeZone(secondsFromGMT: 0)
    utc.dateFormat = "yyyyMMddHHmmss'Z'"
    _ = try await ssl.checked([
        "ca", "-selfsign", "-batch", "-notext", "-config", certFile, "-keyfile", key,
        "-startdate", utc.string(from: Date().addingTimeInterval(-300)),
        "-in", state + "/request", "-out", certificate,
    ])
}

private let tlsRegistryWorker = #"""
    export DOCKAIR_FIXTURE_PASSWORD="$(cat /fixture/password)" DOCKAIR_FIXTURE_REQUESTS=/run/registry.requests
    /fixture/registry /fixture/registry.crt /fixture/registry.key basic >/run/registry.address &
    registry=$!
    while ! test -s /run/registry.address; do kill -0 "$registry"; sleep 0.1; done
    port=$(cut -d: -f2 /run/registry.address)
    mkdir -p /etc/buildkit
    cat >/etc/buildkit/buildkitd.toml <<EOF
    [registry."localhost:$port"]
      http = false
      insecure = false
      ca = ["/fixture/untrusted.crt"]
    [registry."127.0.0.1:$port"]
      http = false
      insecure = false
      ca = ["/fixture/registry.crt"]
    EOF
    unset DOCKAIR_FIXTURE_PASSWORD
    exec buildkitd --config /etc/buildkit/buildkitd.toml --addr unix:///run/buildkit/buildkitd.sock --root /tmp/cache \
      --oci-worker=true --containerd-worker=false --oci-worker-snapshotter=native --oci-worker-net=host
    """#

// HTTP/1.0 requests return a close-delimited body. The stock shim includes OpenSSL.
private let tlsManifestRequest = #"""
    auth=$(printf 'fixture:%s' "$(cat /fixture/password)" | base64 | tr -d '\n')
    printf 'GET /v2/%s/manifests/%s HTTP/1.0\r\nHost: %s\r\nAuthorization: Basic %s\r\nAccept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json\r\n\r\n' "$2" "$3" "$1" "$auth" |
      openssl s_client -quiet -verify_return_error -verify_ip 127.0.0.1 -CAfile /fixture/registry.crt -connect "$1"
    """#
