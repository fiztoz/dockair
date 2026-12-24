import ContainerizationOCI
import CryptoKit
import Foundation
import NIOPosix
import Testing

@testable import DockAirCore

@Test func dockerRegistryCredentialsCannotMoveToAnotherPull() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let gateway = Gateway(store: try Store(directory: root), runtime: FixtureRuntime())
    let auth: JSON = ["username": "fixture", "password": "fixture-secret", "serveraddress": "ghcr.io"]
    let request = try Request(
        method: "POST", uri: "/v1.45/images/create?fromImage=alpine&tag=3.22",
        headers: ["x-registry-auth": try auth.data().base64EncodedString()])
    let response = await gateway.handle(request)
    #expect(response.status == 400 && !String(decoding: response.body, as: UTF8.self).contains("fixture-secret"))
}

@Test func dockerRegistryCredentialScopesMatchTheRequestedImage() throws {
    let ecr = "123456789012.dkr.ecr.us-west-2.amazonaws.com"
    for (address, image) in [
        ("https://index.docker.io/v1/", "docker.io/library/alpine:3.22"),
        ("registry-1.docker.io:443", "docker.io/example/private:latest"),
        ("https://GHCR.io", "ghcr.io/example/private:latest"),
        (ecr, ecr + "/example:latest"),
        ("localhost:5443", "localhost:5443/nested/example:latest"),
    ] {
        let auth = try #require(
            try DockerRegistryCredentials.parse([
                "username": "fixture", "password": "fixture:password", "serveraddress": .string(address),
            ]))
        #expect(try auth.matching(image) == image)
        #expect(throws: APIError.self) { try auth.matching("somewhere.example/nested/private:latest") }
    }
    #expect(
        try DockerRegistryCredentials.authority("localhost:5443")
            != DockerRegistryCredentials.authority("localhost:5444"))
    #expect(
        try DockerRegistryCredentials.authority("docker.io:5000")
            != DockerRegistryCredentials.authority("registry-1.docker.io:5000"))
    #expect(try DockerRegistryCredentials.authority("[0:0:0:0:0:0:0:1]:5443") == "[::1]:5443")
    for invalid in [
        "http://ghcr.io", "https://ghcr.io:", "ghcr.io:0", "ghcr.io:65536", "ghcr.io/path",
        "https://user@ghcr.io", "ghcr.io?token=fixture", "ghcr.io#fragment", "ghcr.io\n",
        "ghcr%2eio", "ghcr_io", "ghcr.io\\example.com", "https:///v1/", "[::::]",
    ] {
        #expect(throws: APIError.self) { try DockerRegistryCredentials.authority(invalid) }
    }
}

@Test func dockerRegistryHeaderKeepsNativeFallbackAndParsesDockerEncodings() throws {
    func request(_ header: String) throws -> Request {
        try Request(method: "POST", uri: "/images/create", headers: ["x-registry-auth": header])
    }
    #expect(try DockerRegistryCredentials.header(request("")) == nil)
    #expect(try DockerRegistryCredentials.header(request("e30=")) == nil)
    #expect(try DockerRegistryCredentials.parse(["serveraddress": "docker.io"]) == nil)
    let pair = Data("fixture:credential:🔑".utf8).base64EncodedString()
    let encoded = try JSON.object(["auth": .string(pair)]).data().base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    let credentials = try #require(try DockerRegistryCredentials.header(request(encoded)))
    #expect(credentials.username == "fixture" && credentials.password == "credential:🔑" && credentials.server == nil)
    #expect(throws: APIError.self) { try DockerRegistryCredentials.header(request("!!!")) }
    for (field, detail) in [("identitytoken", "refresh-token exchange"), ("registrytoken", "pre-issued bearer token")] {
        do {
            _ = try DockerRegistryCredentials.parse(.object([field: "fixture-secret"]), oras: nil)
            Issue.record("unhandled credential kind was accepted")
        } catch let error as APIError {
            #expect(error.status == 501 && error.message.contains(detail) && !error.message.contains("fixture-secret"))
        }
    }
    for bad: JSON in [
        ["username": "alone"], ["password": 1], ["username": "a", "Username": "b"],
        ["username": "f:x", "password": "y"], ["auth": "YQ=="],
    ] {
        #expect(throws: APIError.self) { try DockerRegistryCredentials.parse(bad) }
    }
    let remoteError = RegistryClient.Error.invalidStatus(
        url: "https://example.test/?fixture-secret", .unauthorized, reason: "fixture-secret")
    #expect(DockerRegistryCredentials.transferError(remoteError) == "HTTPS registry returned HTTP 401")
    let stalled = DockerRegistryCredentials.transferError(PullStalled(reference: "ghcr.io/team/app:1"))
    #expect(stalled.hasPrefix("received nothing for ghcr.io/team/app:1 in 5 minutes"))
}

/// docker-java 3.7.1 sends every field, and null for the ones without a value.
@Test func dockerRegistryLoginsCanHaveNullFields() throws {
    var login: JSON = [
        "username": .null, "password": .null, "email": .null, "serveraddress": "https://index.docker.io/v1/",
        "auth": .null, "registrytoken": .null, "identitytoken": .null, "stackOrchestrator": .null,
    ]
    #expect(try DockerRegistryCredentials.parse(login) == nil)
    login["username"] = "fixture"
    login["password"] = "fixture-secret"
    let credentials = try #require(try DockerRegistryCredentials.parse(login))
    #expect(credentials.username == "fixture" && credentials.password == "fixture-secret")
}

/// Apple's registry client waits for an answer without a limit, and `docker pull` waited with it.
@Test func dockerRegistryPullGivesUpOnASilentRegistry() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    // It accepts the connection and never writes.
    let registry = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup)
        .bind(host: "127.0.0.1", port: 0).get()
    let image = "127.0.0.1:\(try #require(registry.localAddress?.port))/team/app:1"
    let login = try #require(try DockerRegistryCredentials.parse(["username": "fixture", "password": "unused"]))
    await #expect(throws: PullStalled.self) {
        _ = try await login.pull(
            image, platform: "linux/arm64", parent: directory, runtime: FixtureRuntime(), stallLimit: .seconds(1)
        ) { _ in }
    }
    // The transfer ends too, with its files.
    try await eventually { try FileManager.default.contentsOfDirectory(atPath: directory).isEmpty }
    try await registry.close()
}

@Test func dockerRegistryTokensRequireAnExplicitTrustedProgramAndMatchingTarget() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let binary = directory + "/oras"
    try Data("#!/bin/sh\nexit 1\n".utf8).write(to: URL(fileURLWithPath: binary))
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary)
    for (key, refresh) in [("IdentityToken", true), ("RegistryToken", false)] {
        let parsed = try #require(
            try DockerRegistryCredentials.parse(
                .object([key: "synthetic", "ServerAddress": "example.test:5000"]), oras: binary))
        #expect(parsed.token?.refresh == refresh)
        #expect(try parsed.matching("example.test:5000/org/image:tag") == "example.test:5000/org/image:tag")
        #expect(throws: APIError.self) { try parsed.matching("example.test:5001/org/image:tag") }
    }
    for fields: JSON in [["RegistryToken": "a\r\nOther: secret"], ["RegistryToken": "a", "IdentityToken": "b"]] {
        #expect(throws: APIError.self) { try DockerRegistryCredentials.parse(fields, oras: binary) }
    }
    #expect(throws: APIError.self) { try DockerRegistryToken.executable("oras") }
    try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: binary)
    #expect(throws: APIError.self) { try DockerRegistryToken.executable(binary) }
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary)
    try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: directory)
    #expect(throws: APIError.self) { try DockerRegistryToken.executable(binary) }
}

@Test func dockerRegistryTokensNeedAVerifiedORASVersion() {
    for version in ["1.4.0", "1.4.3+Homebrew", "1.5.0+Homebrew", "1.5.12"] {
        #expect(DockerRegistryToken.supports(version: "Version:    \(version)\nGo version: go1.27.5\n"), "\(version)")
    }
    for version in ["1.3.2", "1.6.0", "1.50.0", "11.5.0", "2.5.0", "1.5", "1.5.0-rc.1", ""] {
        #expect(!DockerRegistryToken.supports(version: "Version:    \(version)\nGo version: go1.5.0\n"), "\(version)")
    }
}

@Test func dockerRegistryRefreshAuthorizesOnlyTheExactIssuerAndRejectsAmbiguity() throws {
    func parse(_ url: String, registry: String = "registry.example.test:5000") throws -> String {
        try DockerRegistryToken.realm(
            [
                "Basic realm=\"private\"",
                "Bearer realm=\"\(url)\",service=\"example\",scope=\"repository:app:pull,push\"",
            ], registry: registry
        ).url
    }
    #expect(try parse("https://registry.example.test:5000/token") == "https://registry.example.test:5000/token")
    #expect(
        try parse("https://auth.docker.io/token", registry: "registry-1.docker.io") == "https://auth.docker.io/token")
    for url in [
        "http://registry.example.test:5000/token", "https://sibling.example.test:5000/token",
        "https://registry.example.test:5001/token", "https://auth.docker.io/token",
        "https://user@registry.example.test:5000/token", "https://registry.example.test:5000/token?redirect=1",
    ] {
        #expect(throws: APIError.self) { try parse(url) }
    }
    for headers in [
        ["Bearer realm=\"https://first.test\",realm=\"https://second.test\""],
        ["Bearer realm=\"https://first.test\"", "Bearer realm=\"https://first.test\""],
        ["Bearer realm=https://first.test"],
    ] {
        #expect(throws: APIError.self) { try DockerRegistryToken.realm(headers, registry: "first.test") }
    }
}

@Test func dockerRegistryTokenStreamChecksLargeBlobsAndConfinesTheRepository() async throws {
    let parent = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: parent) }
    let workspace = try ArchiveWorkspace(parent: parent)
    let payload = Data(repeating: 42, count: 8 << 20)
    let source = URL(fileURLWithPath: workspace.directory + "/fixture-blob")
    try payload.write(to: source)
    let executable = workspace.directory + "/registry-fixture"
    // No registry or credential store is involved. The executable consumes the config
    // on stdin and writes a multi-chunk blob to stdout like an ORAS blob fetch.
    try Data(
        "#!/bin/sh\n/usr/bin/grep -q registrytoken || exit 1\necho progress >&2\nexec /bin/cat \"$FIXTURE_BLOB\"\n".utf8
    )
    .write(to: URL(fileURLWithPath: executable))
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable)
    let client = try ORASRegistryClient(
        host: "registry.test", name: "org/app", token: "local-fixture",
        runner: ProcessRunner(
            binary: executable, environment: ["FIXTURE_BLOB": source.path]), workspace: workspace)
    let descriptor = Descriptor(
        mediaType: "application/octet-stream", digest: SHA256.hash(data: payload).digestString,
        size: Int64(payload.count))
    let destination = URL(fileURLWithPath: workspace.directory + "/download")
    let received = try await client.fetchBlob(name: "org/app", descriptor: descriptor, into: destination, progress: nil)
    #expect(received.0 == payload.count && received.1.digestString == descriptor.digest)
    #expect(try Data(contentsOf: destination) == payload)
    #expect(try await client.fetchData(name: "org/app", descriptor: descriptor) == payload)
    let oversized = Descriptor(
        mediaType: descriptor.mediaType, digest: descriptor.digest, size: Int64(payload.count) + 1)
    do {
        _ = try await client.fetchData(name: "org/app", descriptor: oversized)
        Issue.record("accepted oversized in-memory registry metadata")
    } catch let error as APIError { #expect(error.status == 413) }
    await #expect(throws: APIError.self) {
        try await client.fetchBlob(name: "foreign", descriptor: descriptor, into: destination, progress: nil)
    }
    let tooShort = Descriptor(mediaType: descriptor.mediaType, digest: descriptor.digest, size: 10)
    await #expect(throws: APIError.self) {
        try await client.fetchBlob(name: "org/app", descriptor: tooShort, into: destination, progress: nil)
    }
}

/// May be pointed at the synthetic HTTPS registry used by verify-registry-credentials.py
/// to exercise the Engine route independently of the Apple image service.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_TOKEN_LOGIN_HOST"] != nil))
func dockerRegistryTokenLoopbackLogin() async throws {
    let environment = ProcessInfo.processInfo.environment
    let host = try #require(environment["DOCKAIR_TEST_TOKEN_LOGIN_HOST"])
    try #require(host.range(of: #"\A127\.0\.0\.1:[0-9]{1,5}\z"#, options: .regularExpression) != nil)
    for (field, variable) in [
        ("identitytoken", "DOCKAIR_FIXTURE_REFRESH"), ("registrytoken", "DOCKAIR_FIXTURE_ACCESS"),
    ] {
        let secret = try #require(environment[variable])
        let request = try Request(
            method: "POST", uri: "/auth",
            body: JSON.object([
                field: .string(secret), "serveraddress": .string(host),
            ]).data())
        let response = try await dockerRegistryLogin(request)
        #expect(response.status == 200)
        #expect(try JSON.decode(response.body)["Status"] == "Login Succeeded")
    }
}
