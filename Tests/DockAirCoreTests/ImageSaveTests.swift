import Foundation
import Testing

@testable import DockAirCore

/// One native store entry: `name` is Apple's display name, `store` the exact
/// store key that `imageStoreReference` reads.
func saveFixtureImage(name: String, store: String, digest: String) -> JSON {
    [
        "buildReference": .string(store),
        "configuration": [
            "name": .string(name), "creationDate": "2026-09-08T00:00:00Z",
            "descriptor": ["digest": .string(digest)],
        ],
        "variants": [["platform": ["os": "linux", "architecture": "arm64"], "size": 1, "config": ["config": [:]]]],
    ]
}

/// The default fixture image is `docker.io/library/alpine:3.22`; these add one
/// more tag of that repository, two prefix-match traps, a digest reference, a
/// display-named image and one dangling digest key.
func saveFixtureRuntime() async -> FixtureRuntime {
    let runtime = FixtureRuntime()
    let hex: (Character) -> String = { String(repeating: String($0), count: 64) }
    for image in [
        saveFixtureImage(
            name: "docker.io/library/alpine:latest", store: "docker.io/library/alpine:latest",
            digest: "sha256:" + hex("b")),
        saveFixtureImage(
            name: "docker.io/library/alpine2:1", store: "docker.io/library/alpine2:1", digest: "sha256:" + hex("c")),
        saveFixtureImage(
            name: "docker.io/library/alpine-extra:1", store: "docker.io/library/alpine-extra:1",
            digest: "sha256:" + hex("d")),
        saveFixtureImage(
            name: "docker.io/library/alpine@sha256:" + hex("2"), store: "docker.io/library/alpine@sha256:" + hex("2"),
            digest: "sha256:" + hex("2")),
        saveFixtureImage(name: "nginx:1.27", store: "docker.io/library/nginx:1.27", digest: "sha256:" + hex("a")),
        saveFixtureImage(name: "sha256:" + hex("0"), store: "sha256:" + hex("0"), digest: "sha256:" + hex("0")),
    ] { await runtime.addImage(image) }
    return runtime
}

@Test func imageSaveResolvesTagsDigestsIdsAndRepositories() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = await saveFixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    func hex(_ character: Character) -> String { String(repeating: String(character), count: 64) }
    let alpine = "docker.io/library/alpine:3.22"
    let latest = "docker.io/library/alpine:latest"
    let alpineDigest = "docker.io/library/alpine@sha256:" + hex("2")
    let nginx = "docker.io/library/nginx:1.27"
    let repository = [alpine, latest, alpineDigest]
    for (query, expected) in [
        ("?names=alpine:3.22", [alpine]),
        // A bare repository selects every local reference of that repository
        // and never prefix-matches alpine2 or alpine-extra.
        ("?names=alpine", repository),
        ("?names=library/alpine", repository),
        ("?names=docker.io/alpine:3.22", [alpine]),
        ("?names=nginx:1.27", [nginx]),
        ("?names=aaaaaaaaaaaa", [nginx]),
        ("?names=" + hex("0"), ["sha256:" + hex("0")]),
        ("?names=alpine@sha256:" + hex("2"), [alpineDigest]),
        (
            "?names=alpine:3.22&names=alpine&names=docker.io/library/alpine:3.22&names=aaaaaaaaaaaa",
            [alpine, latest, alpineDigest, nginx]
        ),
    ] {
        let response = await gateway.handle(try Request(method: "GET", uri: "/images/get" + query))
        #expect(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
        #expect(await runtime.savedImageReferences.last == expected)
    }
    for (uri, expected) in [
        ("/images/alpine/get", repository),
        ("/images/docker.io%2Flibrary%2Falpine%3A3.22/get", [alpine]),
    ] {
        let response = await gateway.handle(try Request(method: "GET", uri: uri))
        #expect(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
        #expect(await runtime.savedImageReferences.last == expected)
    }
}

@Test func imageSaveValidatesRequestsBeforeNativeWork() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = await saveFixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    for (uri, status) in [
        ("/images/get", 400),
        ("/images/get?names=", 400),
        ("/images/get?names=alpine&names=", 400),
        ("/images/get?names=alpine&platform=linux/amd64", 501),
        ("/images/get?names=alpine&platform=linux/amd64&platform=linux/arm64", 400),
        ("/images/get?names=alpine&quiet=1", 501),
        ("/images/get?names=alpine::3.22", 400),
        ("/images/get?names=bad%20name", 400),
        ("/images/get?names=alpine&names=alpine::3.22", 400),
        ("/images/alpine/get?names=alpine", 501),
        ("/images/get?names=busybox", 404),
        ("/images/missing%3Atag/get", 404),
        // A matching content digest does not authorize substituting another
        // repository's tag for the requested pinned reference.
        ("/images/get?names=missing@sha256:" + String(repeating: "a", count: 64), 404),
        ("/images/get?names=sha256:" + String(repeating: "9", count: 64), 404),
    ] {
        let response = await gateway.handle(try Request(method: "GET", uri: uri))
        #expect(response.status == status, "\(uri): \(String(decoding: response.body, as: UTF8.self))")
        #expect(response.stream == nil)
    }
    let platform = await gateway.handle(
        try Request(method: "GET", uri: "/images/get?names=alpine&platform=linux/amd64"))
    #expect(String(decoding: platform.body, as: UTF8.self).contains("Docker API 1.48"))
    for uri in ["/images/get?names=alpine", "/images/alpine/get"] {
        let response = await gateway.handle(try Request(method: "GET", uri: uri, body: Data("{}".utf8)))
        #expect(response.status == 400)
        #expect(response.stream == nil)
    }
    #expect(await runtime.savedImageReferences.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).allSatisfy { !$0.hasPrefix("archive-") })
}

@Test func imageSaveReferenceGrammarIsBounded() throws {
    for name in ["alpine", "my--repo/image_name:Tag-1", "registry.example:5000/team/image:v1", "my__image"] {
        try checkSaveName(name)
    }
    for name in [String(repeating: "a", count: 513), String(repeating: "a", count: 200) + "!", "alpine::3.22"] {
        #expect(throws: APIError.self) { try checkSaveName(name) }
    }
}

@Test func imageSaveStreamsStagedArchiveAndReleasesWorkspace() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = await saveFixtureRuntime()
    await runtime.setImageSaveArchive(Data("streamed-image-archive".utf8))
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let output = directory + "/saved.tar"
    do {
        let result = try await ProcessRunner(binary: "/usr/bin/curl").run(
            [
                "--silent", "--show-error", "--unix-socket", server.socket, "--output", output,
                "http://localhost/v1.45/images/get?names=alpine:3.22",
            ], timeout: .seconds(5))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(try Data(contentsOf: URL(fileURLWithPath: output)) == Data("streamed-image-archive".utf8))
        try await eventually {
            ((try? FileManager.default.contentsOfDirectory(atPath: directory + "/state")) ?? []).allSatisfy {
                !$0.hasPrefix("archive-")
            }
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test func imageSaveAbandonedResponseReleasesStagingAfterNativeSave() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = await saveFixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    var response: Response? = await gateway.handle(
        try Request(method: "GET", uri: "/images/get?names=alpine:3.22"))
    #expect(response?.status == 200 && response?.stream != nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).contains { $0.hasPrefix("archive-") })
    #expect(await runtime.savedImageReferences == [["docker.io/library/alpine:3.22"]])
    response = nil
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).allSatisfy { !$0.hasPrefix("archive-") })
}

@Test func imageSaveNativeFailureSurfacesBeforeResponse() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = await saveFixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    await runtime.setImageSaveFailure()
    let response = await gateway.handle(try Request(method: "GET", uri: "/images/get?names=alpine:3.22"))
    #expect(response.status == 502)
    #expect(String(decoding: response.body, as: UTF8.self).contains("fixture image save failure"))
    #expect(response.stream == nil)
    #expect(await runtime.savedImageReferences == [["docker.io/library/alpine:3.22"]])
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).allSatisfy { !$0.hasPrefix("archive-") })
}
