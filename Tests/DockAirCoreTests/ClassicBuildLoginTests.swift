import Foundation
import NIOEmbedded
import NIOPosix
import Synchronization
import Testing

@testable import DockAirCore

private let saved: JSON = ["username": "fixture", "password": "fixture-secret"]

private func header(_ config: JSON) throws -> String { try config.data().base64EncodedString() }

private func logins(_ config: JSON) throws -> BuildRegistryLogins {
    try BuildRegistryLogins(
        Request(method: "POST", uri: "/build", headers: ["x-registry-config": try header(config)]))
}

/// One classic build through the socket, with Apple's CLI replaced by a script that exits with `code`.
/// `arguments` is nil if the builder did not start. The client leaves once the output contains `marker`.
private func classicBuild(
    _ dockerfile: String, query: String = "", config: JSON, runtime: FixtureRuntime = FixtureRuntime(),
    code: Int32 = 0, until marker: String? = nil
) async throws -> (body: String, arguments: [String]?) {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(
        store: try Store(directory: directory + "/state"), runtime: runtime,
        containerBinary: try fakeContainer(directory, code: code))
    try rootfsTar([rootfsTarEntry("Dockerfile", content: Data(dockerfile.utf8))]).write(
        to: URL(fileURLWithPath: directory + "/context.tar"))
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let client = [
        "--silent", "--show-error", "--no-buffer", "--unix-socket", server.socket, "-H",
        "X-Registry-Config: " + (try header(config)), "--data-binary", "@" + directory + "/context.tar",
        "http://localhost/v1.45/build?t=login:1" + query,
    ]
    let output = Mutex("")
    struct Left: Error {}
    do {
        try await withTimeout(.seconds(30)) {
            _ = try await ProcessRunner(binary: "/usr/bin/curl").stream(client) { _, data in
                // JSON may escape a slash.
                let text = output.withLock { text -> String in
                    text += String(decoding: data, as: UTF8.self).replacing("\\/", with: "/")
                    return text
                }
                if let marker, text.contains(marker) { throw Left() }
            }
        }
    } catch is Left {
    } catch {
        await server.stop()
        throw error
    }
    await server.stop()
    let arguments = try? String(contentsOfFile: directory + "/arguments", encoding: .utf8)
    return (output.withLock { $0 }, arguments?.split(separator: "\n").map(String.init))
}

@Test func classicBuildPicksTheLoginOfTheImageRegistry() throws {
    for (key, image) in [
        ("https://index.docker.io/v1/", "docker.io/library/alpine:3.22"),
        ("https://index.docker.io/v1/", "index.docker.io/team/app:1"),
        ("ghcr.io", "ghcr.io/team/app:1"), ("https://ghcr.io", "ghcr.io/team/app:1"),
        ("https://ghcr.io/v2/team", "ghcr.io/team/app:1"), ("http://localhost:5443/v1/", "localhost:5443/app:1"),
        ("registry-1.docker.io", "registry-1.docker.io/team/app:1"),
    ] {
        let login = try #require(try logins([key: saved]).login(for: image), "\(key) \(image)")
        #expect(login.username == "fixture" && login.password == "fixture-secret")
        #expect(try login.matching(image) == image)
    }
    // Moby reads one key for Docker Hub, and never sends a login to another host or port.
    for (key, image) in [
        ("docker.io", "docker.io/library/alpine:3.22"), ("ghcr.io", "docker.io/library/alpine:3.22"),
        ("https://index.docker.io/v1/", "ghcr.io/team/app:1"), ("ghcr.io", "x.ghcr.io/app:1"),
        ("localhost:5443", "localhost:5444/app:1"),
        ("https://index.docker.io/v1/", "registry-1.docker.io/team/app:1"),
    ] {
        #expect(try logins([key: saved]).login(for: image) == nil, "\(key) \(image)")
    }
}

@Test func classicBuildReadsOnlyTheLoginItNeeds() throws {
    let config: JSON = [
        "https://index.docker.io/v1/access-token": saved, "broken.example": 1, "empty.example": [:],
        "token.example": ["identitytoken": "fixture-secret"],
        "ghcr.io": ["username": "fixture", "password": "fixture-secret", "ServerAddress": "https://ghcr.io/a/b"],
    ]
    let logins = try logins(config)
    #expect(try logins.login(for: "docker.io/library/alpine:3.22") == nil)
    #expect(try logins.login(for: "broken.example/app:1") == nil)
    #expect(try logins.login(for: "empty.example/app:1") == nil)
    #expect(try logins.login(for: "ghcr.io/team/app:1")?.server == "ghcr.io")
    #expect(throws: APIError.self) { try logins.login(for: "token.example/app:1") }
    // Docker's Go client sends `null` for a program that gave it no logins.
    #expect(try DockAirCoreTests.logins(.null).isEmpty)
}

@Test func classicBuildPullsOnlyWhatTheBuilderCannot() async throws {
    // The fixture stores every image, but only for linux/arm64.
    func pulls(_ config: JSON, platform: String = "linux/amd64", refresh: Bool = false) async throws -> [String] {
        let images = ["ghcr.io/team/app:1", "alpine:3.22", "not an image"].map {
            BuildImage(name: $0, platform: platform)
        }
        return try await logins(config).pulls(for: images, refresh: refresh, runtime: FixtureRuntime()).map {
            "\($0.reference) \($0.platform) \($0.login?.username ?? "-")"
        }
    }
    let app = "ghcr.io/team/app:1 linux/amd64 fixture"
    let alpine = "docker.io/library/alpine:3.22 linux/amd64 -"
    #expect(try await pulls(["ghcr.io": saved]) == [app])
    #expect(try await pulls(["ghcr.io": saved], platform: "linux/arm64").isEmpty)
    #expect(try await pulls(["ghcr.io": saved], refresh: true) == [app, alpine])
    #expect(try await pulls(["elsewhere.example": saved], refresh: true).isEmpty)
    #expect(try await pulls([:], refresh: true).isEmpty)
}

@Test func classicBuildLooksForTheExactPlatform() async throws {
    var stored = fixtureImage
    stored["variants"] = [["platform": ["os": "linux", "architecture": "arm", "variant": "v7"]]]
    let runtime = FixtureRuntime()
    await runtime.setImageLookupOverrides(["ghcr.io/team/app:1": stored])
    for (platform, isStored) in [("linux/arm/v7", true), ("linux/arm/v6", false), ("linux/arm64", false)] {
        let image = BuildImage(name: "ghcr.io/team/app:1", platform: platform)
        let pulls = try await logins(["ghcr.io": saved]).pulls(for: [image], refresh: false, runtime: runtime)
        #expect(pulls.isEmpty == isStored, "\(platform)")
    }
}

/// BuildKit fetches the layers of a mounted image itself, without a login. So the host pulls it only for `--pull`.
@Test func classicBuildPullsAMountedImageOnlyToRefreshIt() async throws {
    let images = ["ghcr.io/team/app:1", "alpine"].map {
        BuildImage(name: $0, platform: "linux/amd64", mounted: true)
    }
    for refresh in [false, true] {
        let pulls = try await logins(["ghcr.io": saved]).pulls(
            for: images, refresh: refresh, runtime: FixtureRuntime())
        // BuildKit asks for the full name.
        #expect(pulls.map(\.name) == (refresh ? ["ghcr.io/team/app:1", "docker.io/library/alpine:latest"] : []))
    }
}

/// docker-py sends every saved login with each build, so one login used to fail them all.
@Test func classicBuildRunsWithLoginsForOtherRegistries() async throws {
    for (query, pull) in [("", false), ("&pull=1", true)] {
        let runtime = FixtureRuntime()
        let result = try await classicBuild(
            "FROM alpine:3.22\n", query: query, config: ["ghcr.io": saved], runtime: runtime)
        let arguments = try #require(result.arguments, "\(result.body)")
        #expect(arguments.contains("--pull") == pull)
        #expect(result.body.contains("Successfully built") && !result.body.contains("fixture-secret"))
        #expect(await !runtime.imageLookups.contains("docker.io/library/alpine:3.22"))
    }
}

/// An Amazon ECR login takes more than 3 KB. Go's server, and so Moby, reads 1 MiB of headers.
@Test func classicBuildAcceptsManyLargeLogins() async throws {
    let large: JSON = ["username": "AWS", "password": .string(String(repeating: "x", count: 6000))]
    let config = Dictionary(uniqueKeysWithValues: (1...30).map { ("\($0).example", large) })
    let result = try await classicBuild("FROM alpine:3.22\n", config: .object(config))
    #expect(result.arguments != nil, "\(result.body.prefix(300))")
}

/// Moby looks for the image before the login (v26.1.0 daemon/images/image_builder.go,
/// `GetImageAndReleasableLayer`), so a login that DockAir cannot use does not matter then.
@Test(arguments: [saved, ["identitytoken": "fixture-secret"]] as [JSON])
func classicBuildUsesAStoredImageWithoutItsLogin(login: JSON) async throws {
    let runtime = FixtureRuntime()
    let result = try await classicBuild("FROM localhost:1/app:1\n", config: ["localhost:1": login], runtime: runtime)
    #expect(result.arguments != nil, "\(result.body)")
    #expect(await runtime.imageLookups.contains("localhost:1/app:1"))
}

/// The fixture stores only linux/arm64. Nothing listens on port 1, so the pull cannot finish.
/// scripts/verify-registry-credentials.py covers a pull that does, and a wrong password.
@Test(arguments: [
    ("FROM --platform=linux/amd64 localhost:1/app:1\n", ""), ("FROM --platform=x86_64 localhost:1/app:1\n", ""),
    // No container here could run these, but a build can copy files from them.
    ("FROM --platform=linux/arm/v7 localhost:1/app:1\n", ""),
    ("FROM localhost:1/app:1\n", "&platform=linux/arm64,linux/386"),
    ("FROM localhost:1/app:1\n", "&pull=1"),
    ("FROM alpine:3.22\nRUN --mount=from=localhost:1/app:1,target=/app true\n", "&pull=1"),
])
func classicBuildPullsWithTheLoginBeforeTheBuilderStarts(dockerfile: String, query: String) async throws {
    let announced = "Pulling localhost:1/app:1 with the client's registry login"
    let result = try await classicBuild(
        dockerfile, query: query, config: ["localhost:1": saved], until: announced)
    #expect(result.body.contains(announced) && !result.body.contains("fixture-secret"))
    #expect(result.arguments == nil)
}

/// After `docker load` of an image, `docker tag` and a new pull, Apple's lookup returns the tagged old image for
/// the full name, but the new one for a short name. The builder asks for the name in the Dockerfile.
@Test func classicBuildRefusesAnotherImageOfTheSameName() async throws {
    let runtime = FixtureRuntime()
    let name = "docker.io/library/alpine:3.22"
    let digest = "sha256:" + String(repeating: "0", count: 64)
    await runtime.useAppleLookup(name, finds: "docker.io/library/old:1", digest: digest)
    for base in [name, "alpine:3.22"] {
        let next = "Pulling localhost:1/app:1"
        let result = try await classicBuild(
            "FROM \(base)\nFROM localhost:1/app:1\n", query: "&pull=1", config: ["localhost:1": saved],
            runtime: runtime, until: next)
        let refusal = "resolves \(name) to a different image, docker.io/library/old:1"
        #expect(result.body.contains(refusal) == (base == name), "\(result.body)")
        #expect(result.body.contains(next) == (base != name), "\(result.body)")
        #expect(result.arguments == nil)
    }
}

@Test func classicBuildRefusesWhatItCannotPull() async throws {
    let token = try await classicBuild(
        "FROM localhost:1/app:1\n", query: "&pull=1", config: ["localhost:1": ["identitytoken": "fixture-secret"]])
    #expect(token.arguments == nil && token.body.contains("IdentityToken") && !token.body.contains("fixture-secret"))
    let request = try Request(method: "POST", uri: "/build", headers: ["x-registry-auth": try header(saved)])
    #expect(throws: APIError.self) { try BuildRegistryLogins(request) }
}

/// A Dockerfile that BuildKit refuses, and one that is too large for Apple's CLI.
@Test(arguments: ["${TAG:?unset}\n", "1\n#" + String(repeating: "x", count: maxDockerfileBytes)])
func classicBuildLeavesOtherDockerfilesToTheBuilder(rest: String) async throws {
    let result = try await classicBuild(
        "FROM --platform=linux/amd64 localhost:1/app:" + rest, config: ["localhost:1": saved])
    #expect(result.arguments != nil, "\(result.body)")
}

/// The builder accepts this Dockerfile, so nothing else would tell why it had no login.
@Test(arguments: ["", "&q=1"])
func classicBuildSaysWhyItUsedNoLogin(query: String) async throws {
    let nested = String(repeating: "${A:-", count: 60) + "1" + String(repeating: "}", count: 60)
    let result = try await classicBuild(
        "FROM --platform=linux/amd64 localhost:1/app:\(nested)\n", query: query, config: ["localhost:1": saved],
        code: 1)
    #expect(result.body.contains("without the client's registry logins: the variables"), "\(result.body)")
}

/// Like Apple's CLI, it deletes its export directory after SIGTERM.
private func tidyBuilder(in directory: String) throws -> String {
    let path = directory + "/container"
    try """
    #!/bin/sh
    trap 'kill $!; rmdir "$0.export"; exit 1' TERM
    mkdir "$0.export"
    sleep 60 > /dev/null 2>&1 &
    wait

    """.write(toFile: path, atomically: true, encoding: .utf8)
    chmod(path, 0o700)
    return path
}

private let dockair = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent(".build/debug/dockair")

@Test func interruptedBuildCommandLetsAppleCleanUp() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let export = try tidyBuilder(in: directory) + ".export"
    let command = Process()
    command.executableURL = dockair
    command.arguments = ["build", "."]
    command.environment = ["DOCKAIR_CONTAINER": directory + "/container"]
    command.standardError = FileHandle.nullDevice
    try command.run()
    try await eventually { FileManager.default.fileExists(atPath: export) }
    command.interrupt()
    try await eventually { !command.isRunning }
    #expect(!FileManager.default.fileExists(atPath: export))
}

/// Like Moby's. A pull that waits for its registry and a long step write nothing, so only the closed connection
/// shows that the client left.
@Test(arguments: [true, false])
func classicBuildEndsWithItsClient(whilePulling: Bool) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    // The registry accepts the connection and never answers.
    let registry = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup)
        .bind(host: "127.0.0.1", port: 0).get()
    let host = "127.0.0.1:\(try #require(registry.localAddress?.port))"
    let state = directory + "/state"
    let builder = try tidyBuilder(in: directory)
    let server = try await GatewayServer.start(
        gateway: Gateway(store: try Store(directory: state), runtime: FixtureRuntime(), containerBinary: builder),
        socket: directory + "/docker.sock")
    let dockerfile = "FROM \(whilePulling ? host + "/app:1" : "scratch")\n"
    try rootfsTar([rootfsTarEntry("Dockerfile", content: Data(dockerfile.utf8))]).write(
        to: URL(fileURLWithPath: directory + "/context.tar"))
    let request = [
        "--silent", "--unix-socket", server.socket, "-H", "X-Registry-Config: " + (try header([host: saved])),
        "--data-binary", "@" + directory + "/context.tar", "http://localhost/v1.45/build?pull=1",
    ]
    let client = Task { try await ProcessRunner(binary: "/usr/bin/curl").run(request, timeout: .seconds(60)) }
    try await eventually(timeout: .seconds(20)) {
        let files = try FileManager.default.contentsOfDirectory(atPath: whilePulling ? state : directory)
        return files.contains { whilePulling ? $0.hasPrefix("archive-") : $0 == "container.export" }
    }
    client.cancel()
    // Without its client the pull would go on for 40 seconds and the builder for 60.
    try await eventually(timeout: .seconds(20)) {
        try FileManager.default.contentsOfDirectory(atPath: state + "/builds").isEmpty
    }
    #expect(!FileManager.default.fileExists(atPath: builder + ".export"))
    await server.stop()
    try await registry.close()
}

/// Apple's service finishes a pull that has started, but the next one must not start.
@Test func classicBuildStopsPullingWithoutItsClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.holdImagePull()
    let gateway = Gateway(
        store: try Store(directory: directory + "/state"), runtime: runtime,
        containerBinary: try fakeContainer(directory, code: 0))
    let dockerfile = Data("FROM alpine:3.21\nFROM alpine:3.22\nFROM localhost:1/app:1\n".utf8)
    let request = try Request(
        method: "POST", uri: "/v1.45/build?q=1&pull=1", headers: ["x-registry-config": header(["localhost:1": saved])],
        body: rootfsTar([rootfsTarEntry("Dockerfile", content: dockerfile)]))
    let stream = try #require(await gateway.handle(request).stream)
    let build = Task { try await stream(HTTPOutput(channel: EmbeddedChannel())) }
    try await eventually { await runtime.pullPlatforms.count == 1 }
    build.cancel()
    await runtime.releaseImagePull()
    _ = await build.result
    #expect(await runtime.pullPlatforms.count == 1)
}

@Test func classicBuildStopsLookingForImagesWithoutItsClient() async throws {
    let runtime = FixtureRuntime()
    let logins = try logins(["ghcr.io": saved])
    let lookup = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await logins.pulls(
            for: [BuildImage(name: "ghcr.io/team/app:1", platform: "linux/arm64")], refresh: false, runtime: runtime)
    }
    await #expect(throws: CancellationError.self) { try await lookup.value }
    #expect(await runtime.imageLookups.isEmpty)
}
