import CryptoKit
import Foundation
import Testing

@testable import DockAirCore

func legacySha256(_ data: Data) -> String {
    "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// A small layer tar holding one marker file.
func legacyLayer(_ marker: String) -> Data {
    rootfsTar([
        rootfsTarEntry("etc/", type: 53, mode: 0o755), rootfsTarEntry("etc/marker", content: Data(marker.utf8)),
    ])
}

/// An image configuration whose `rootfs.diff_ids` are the digests of `layers`.
func legacyConfig(layers: [Data], os: String = "linux", history: [JSON]? = nil) throws -> Data {
    let config: JSON = [
        "architecture": "arm64", "os": .string(os), "created": "2020-01-02T03:04:05Z",
        "config": ["Cmd": ["sh"], "Labels": ["legacy": "true"]], "container_config": ["Cmd": ["build"]],
        "rootfs": ["type": "layers", "diff_ids": .array(layers.map { .string(legacySha256($0)) })],
        "history": .array(history ?? layers.map { _ in ["created_by": "step"] }),
    ]
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(config)
}

struct LegacyImage {
    var tags: [String]
    var layers: [Data]
    var os = "linux"
    /// What the archive stores for each layer, when it is not the plain tar.
    var stored: [Data]?
}

/// The classic layout of Docker 24 and earlier: `<id>.json`, `<layer>/layer.tar`
/// and `manifest.json`, with a layer that repeats an earlier one saved as a
/// symlink to its first copy (`saveLayer` in Moby v24 `image/tarexport/save.go`).
func legacyClassicArchive(
    _ images: [LegacyImage], extra: [Data] = [], symlinkDuplicates: Bool = true, repositories: Bool = true
) throws -> Data {
    var entries: [Data] = []
    var first: [String: String] = [:]
    var written: Set<String> = []
    var items: [JSON] = []
    for (number, image) in images.enumerated() {
        let config = try legacyConfig(layers: image.layers, os: image.os)
        let configName = String(legacySha256(config).dropFirst(7)) + ".json"
        if written.insert(configName).inserted { entries.append(rootfsTarEntry(configName, content: config)) }
        var paths: [String] = []
        for (index, layer) in image.layers.enumerated() {
            let path = "image\(number)layer\(index)/layer.tar"
            if let earlier = first[legacySha256(layer)], symlinkDuplicates {
                entries.append(rootfsTarEntry(path, type: 50, link: "../" + earlier))
            } else {
                entries.append(rootfsTarEntry(path, content: image.stored?[index] ?? layer))
                first[legacySha256(layer)] = path
            }
            paths.append(path)
        }
        items.append(["Config": .string(configName), "RepoTags": .strings(image.tags), "Layers": .strings(paths)])
    }
    entries += extra
    entries.append(rootfsTarEntry("manifest.json", content: try JSON.array(items).data()))
    if repositories { entries.append(rootfsTarEntry("repositories", content: Data("{}".utf8))) }
    return rootfsTar(entries)
}

private struct LoadedLayout {
    let root: String
    let index: JSON

    func blob(_ digest: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: root + "/blobs/sha256/" + digest.dropFirst(7)))
    }
    func manifest(_ position: Int) throws -> JSON {
        try JSON.decode(blob(index["manifests"].array[position]["digest"].string))
    }
    func annotation(_ position: Int, _ key: String = "io.containerd.image.name") -> String {
        index["manifests"].array[position]["annotations"][key].string
    }
    var names: [String] { index["manifests"].array.indices.map { annotation($0) } }
    var blobNames: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root + "/blobs/sha256")) ?? []).sorted()
    }
}

private struct LegacyFixture: Sendable {
    let directory: String
    let runtime: FixtureRuntime
    let gateway: Gateway
    let server: GatewayServer

    /// Posts to `/images/load` over the socket, so the streamed body is read as a client does.
    func upload(_ body: Data, query: String = "") async throws -> (status: Int, lines: [JSON], stream: String) {
        let path = directory + "/upload-" + newID()
        try body.write(to: URL(fileURLWithPath: path))
        let result = try await ProcessRunner(binary: "/usr/bin/curl").run(
            [
                "--silent", "--show-error", "--unix-socket", server.socket, "--request", "POST",
                "--data-binary", "@" + path, "--write-out", "\n%{http_code}",
                "http://localhost/v1.45/images/load" + query,
            ], timeout: .seconds(30))
        let text = String(decoding: result.stdout, as: UTF8.self)
        let split = try #require(text.range(of: "\n", options: .backwards))
        let lines = text[..<split.lowerBound].split(separator: "\n").compactMap {
            try? JSON.decode(Data($0.utf8))
        }
        return (
            Int(text[split.upperBound...]) ?? 0, lines, lines.map { $0["stream"].string }.joined()
        )
    }

    func layout(_ position: Int = 0) async throws -> LoadedLayout {
        let archive = try #require(await runtime.loadedImageArchives.dropFirst(position).first)
        let root = directory + "/loaded-\(position)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try archive.write(to: URL(fileURLWithPath: root + ".tar"))
        _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(
            ["-xf", root + ".tar", "-C", root], timeout: .seconds(10))
        return LoadedLayout(
            root: root, index: try JSON.decode(Data(contentsOf: URL(fileURLWithPath: root + "/index.json"))))
    }

    var stagedDirectories: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory + "/state")) ?? []).filter {
            $0.hasPrefix("archive-")
        }
    }
}

private func withLegacyFixture(_ body: (LegacyFixture) async throws -> Void) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let fixture = LegacyFixture(directory: directory, runtime: runtime, gateway: gateway, server: server)
    do {
        try await body(fixture)
    } catch {
        await gateway.closeStreams()
        await server.stop()
        throw error
    }
    await gateway.closeStreams()
    await server.stop()
}

private func compress(_ data: Data, with tool: String, in directory: String) async throws -> Data {
    let input = directory + "/compress-" + newID()
    try data.write(to: URL(fileURLWithPath: input))
    let output = try await ProcessRunner(binary: "/bin/sh").checked(["-c", "\"$1\" -c \"$2\"", "sh", tool, input])
    return output
}

private let loading = "Loading image archive with Apple Container\n"

@Test func legacyLoadConvertsASingleTaggedImageAndKeepsItsBytes() async throws {
    try await withLegacyFixture { f in
        let layer = legacyLayer("one")
        let config = try legacyConfig(layers: [layer])
        let events = await f.gateway.legacyTestEvents()
        let response = try await f.upload(
            try legacyClassicArchive([LegacyImage(tags: ["example.com/app:v1"], layers: [layer])]))
        #expect(response.status == 200)
        // One `load` event per native reference, as for an OCI layout.
        var iterator = events.makeAsyncIterator()
        let event = try #require(await iterator.next())
        #expect(event["Action"] == "load")
        #expect(event["Actor"]["ID"] == "docker.io/library/loaded:latest")
        #expect(response.stream == loading + "Loaded image: example.com/app:v1\n")
        let loaded = try await f.layout()
        #expect(loaded.index["manifests"].array.count == 1)
        let descriptor = loaded.index["manifests"].array[0]
        for key in [
            "org.opencontainers.image.ref.name", "io.containerd.image.name", "com.apple.containerization.image.name",
        ] {
            #expect(descriptor["annotations"][key] == "example.com/app:v1")
        }
        #expect(descriptor["platform"] == ["os": "linux", "architecture": "arm64"])
        #expect(descriptor["mediaType"] == "application/vnd.oci.image.manifest.v1+json")
        let manifest = try loaded.manifest(0)
        // The config is the archive's own file, and the layer is the plain tar it hashed.
        #expect(manifest["config"]["digest"] == .string(legacySha256(config)))
        #expect(try loaded.blob(manifest["config"]["digest"].string) == config)
        #expect(manifest["layers"].array.count == 1)
        #expect(manifest["layers"].array[0]["digest"] == .string(legacySha256(layer)))
        #expect(manifest["layers"].array[0]["mediaType"] == "application/vnd.oci.image.layer.v1.tar")
        #expect(manifest["layers"].array[0]["size"] == .integer(Int64(layer.count)))
        #expect(try loaded.blob(manifest["layers"].array[0]["digest"].string) == layer)
        // The converted layout, not the upload, is what the loader reads.
        #expect(!FileManager.default.fileExists(atPath: loaded.root + "/manifest.json"))
        #expect(!FileManager.default.fileExists(atPath: loaded.root + "/repositories"))
        #expect(
            try Data(contentsOf: URL(fileURLWithPath: loaded.root + "/oci-layout"))
                == Data(#"{"imageLayoutVersion":"1.0.0"}"#.utf8))
        #expect(f.stagedDirectories.isEmpty)
    }
}

@Test func legacyLoadMapsEveryImageTagAndLayerInOrder() async throws {
    try await withLegacyFixture { f in
        let base = legacyLayer("base")
        let top = legacyLayer("top")
        await f.runtime.queueImageLoads([["docker.io/library/alpine:3.22"], ["docker.io/library/busybox:1"]])
        let response = try await f.upload(
            try legacyClassicArchive([
                LegacyImage(
                    tags: ["alpine:3.22", "example.com/team/app:v2", "localhost:5000/app:dev"], layers: [base]),
                LegacyImage(tags: ["busybox:1"], layers: [base, top]),
            ]))
        #expect(response.status == 200)
        #expect(
            response.stream
                == loading + "Loaded image: alpine:3.22\nLoaded image: example.com/team/app:v2\n"
                + "Loaded image: localhost:5000/app:dev\nLoaded image: busybox:1\n")
        // Apple's loader gets one image per call, whose index names only the first tag.
        #expect(await f.runtime.loadedImageArchives.count == 2)
        let first = try await f.layout(0)
        let second = try await f.layout(1)
        #expect(first.names == ["docker.io/library/alpine:3.22"])
        #expect(second.names == ["docker.io/library/busybox:1"])
        // The other names are applied by tag from the name that loaded, in order, between the loads.
        #expect(
            await f.runtime.imageCalls == [
                "load", "tag example.com/team/app:v2", "tag localhost:5000/app:dev", "load",
            ])
        #expect(await f.runtime.tagCalls.map(\.source) == Array(repeating: "docker.io/library/alpine:3.22", count: 2))
        #expect(
            try second.manifest(0)["layers"].array.map { $0["digest"].string } == [
                legacySha256(base), legacySha256(top),
            ])
        // Each layout holds only its own blobs: config, manifest and layers.
        #expect(first.blobNames.count == 3)
        #expect(second.blobNames.count == 4)
        #expect(try first.blob(legacySha256(base)) == base)
    }
}

@Test func legacyLoadLoadsEntriesWithTheSameManifestAsOneImage() async throws {
    try await withLegacyFixture { f in
        let shared = legacyLayer("same")
        await f.runtime.queueImageLoads([["docker.io/library/a:1"], ["docker.io/library/b:1"]])
        let response = try await f.upload(
            try legacyClassicArchive([
                LegacyImage(tags: ["example.com/a:1", "example.com/a:2"], layers: [shared]),
                LegacyImage(tags: ["example.com/b:1"], layers: [shared, legacyLayer("b")]),
                LegacyImage(tags: ["example.com/a:3", "example.com/a:2"], layers: [shared]),
            ]))
        #expect(response.status == 200, "\(response.lines)")
        // `a:2` moves to the third entry, which is the first image again.
        #expect(await f.runtime.loadedImageArchives.count == 2)
        #expect(try await f.layout(0).names == ["example.com/a:1"])
        #expect(
            await f.runtime.imageCalls == ["load", "tag example.com/a:3", "tag example.com/a:2", "load"])
        // Moby still reports every entry's tags, in archive order.
        #expect(
            response.stream
                == loading + "Loaded image: example.com/a:1\nLoaded image: example.com/a:2\n"
                + "Loaded image: example.com/b:1\nLoaded image: example.com/a:3\nLoaded image: example.com/a:2\n")
    }
}

@Test func legacyLoadRemovesWhatItCreatedWhenALaterNativeStepFails() async throws {
    let archive = try legacyClassicArchive([
        LegacyImage(tags: ["example.com/a:1", "example.com/a:2"], layers: [legacyLayer("a")]),
        LegacyImage(tags: ["example.com/b:1"], layers: [legacyLayer("b")]),
        LegacyImage(tags: ["example.com/c:1"], layers: [legacyLayer("c")]),
    ])
    let queue = [["docker.io/library/a:1"], ["docker.io/library/b:1"], ["docker.io/library/c:1"]]
    try await withLegacyFixture { f in
        // The second load fails: the first image and its extra tag are removed, newest first.
        await f.runtime.queueImageLoads(queue)
        await f.runtime.failImageLoadCall(2)
        let loadFailure = try await f.upload(archive)
        #expect(loadFailure.status == 200)
        #expect(loadFailure.stream == loading)
        #expect(loadFailure.lines.last?["error"].string.contains("fixture image load failure") == true)
        #expect(await f.runtime.deletedImages == ["example.com/a:2", "docker.io/library/a:1"])
        #expect(await f.runtime.imageCalls == ["load", "tag example.com/a:2", "load"])
    }
    try await withLegacyFixture { f in
        // A failing tag removes the loaded name and the tags already applied, and stops the sequence.
        await f.runtime.queueImageLoads(queue)
        await f.runtime.failTags(["example.com/a:2"])
        let tagFailure = try await f.upload(archive)
        #expect(tagFailure.stream == loading)
        #expect(tagFailure.lines.last?["error"].string.contains("fixture image tag failure") == true)
        #expect(await f.runtime.deletedImages == ["docker.io/library/a:1"])
        #expect(await f.runtime.loadedImageArchives.count == 1)
    }
    try await withLegacyFixture { f in
        // A loader that answers with other than one image per call is a bad gateway.
        await f.runtime.queueImageLoads([["docker.io/library/a:1", "docker.io/library/extra:1"]])
        let wrong = try await f.upload(archive)
        #expect(wrong.stream == loading)
        #expect(wrong.lines.last?["error"].string.contains("returned 2 images") == true)
        #expect(await f.runtime.deletedImages == ["docker.io/library/extra:1", "docker.io/library/a:1"])
        #expect(await f.runtime.loadedImageArchives.count == 1)
    }
}

@Test func legacyLoadStoresADuplicateLayerSavedAsASymlinkOnce() async throws {
    try await withLegacyFixture { f in
        let shared = legacyLayer("shared")
        let archive = try legacyClassicArchive([
            LegacyImage(tags: ["example.com/a:1"], layers: [shared]),
            LegacyImage(tags: ["example.com/b:1"], layers: [shared, legacyLayer("b")]),
        ])
        // The second image's copy really is a link in the upload.
        #expect(archive.range(of: Data("../image0layer0/layer.tar".utf8)) != nil)
        let response = try await f.upload(archive)
        #expect(response.status == 200, "\(response.lines)")
        // The second image is the second native load; its layer is the first image's file.
        let loaded = try await f.layout(1)
        #expect(try loaded.manifest(0)["layers"].array[0]["digest"] == .string(legacySha256(shared)))
        #expect(try loaded.blob(legacySha256(shared)) == shared)
        #expect(loaded.blobNames.count == 4)
        // Without symlinks the same bytes are two files and still one blob.
        let copied = try await f.upload(
            try legacyClassicArchive(
                [
                    LegacyImage(tags: ["example.com/a:1"], layers: [shared]),
                    LegacyImage(tags: ["example.com/b:1"], layers: [shared]),
                ], symlinkDuplicates: false))
        #expect(copied.status == 200, "\(copied.lines)")
        // Two stored copies of one layer are one image here: a single load, the second name applied by tag.
        #expect(await f.runtime.loadedImageArchives.count == 3)
        #expect(try await f.layout(2).manifest(0)["layers"].array[0]["digest"] == .string(legacySha256(shared)))
        #expect(await f.runtime.tagCalls.map(\.target) == ["example.com/b:1"])
    }
}

@Test func legacyLoadNamesUntaggedImagesByDigestAndListsTheirIDsLikeMoby() async throws {
    try await withLegacyFixture { f in
        let layer = legacyLayer("untagged")
        let response = try await f.upload(
            try legacyClassicArchive([LegacyImage(tags: [], layers: [layer])]))
        #expect(response.status == 200)
        let loaded = try await f.layout()
        let digest = loaded.index["manifests"].array[0]["digest"].string
        #expect(response.stream == loading + "Loaded image ID: \(digest)\n")
        for key in [
            "org.opencontainers.image.ref.name", "io.containerd.image.name", "com.apple.containerization.image.name",
        ] {
            #expect(loaded.annotation(0, key) == untaggedCommitRepository + "@" + digest)
        }
        #expect(try loaded.manifest(0)["layers"].array.count == 1)

        // Moby prints the IDs of every image, but only when the last image has no tag.
        let other = legacyLayer("other")
        let tagged = LegacyImage(tags: ["example.com/t:1"], layers: [layer])
        let bare = LegacyImage(tags: [], layers: [other])
        let tailBare = try await f.upload(try legacyClassicArchive([tagged, bare]))
        let ids = [try await f.layout(1), try await f.layout(2)].map { $0.index["manifests"].array[0]["digest"].string }
        #expect(
            tailBare.stream
                == loading + "Loaded image: example.com/t:1\nLoaded image ID: \(ids[0])\nLoaded image ID: \(ids[1])\n")
        let headBare = try await f.upload(try legacyClassicArchive([bare, tagged]))
        #expect(headBare.stream == loading + "Loaded image: example.com/t:1\n")
    }
}

@Test func legacyLoadMovesATagToTheLastImageThatListsItAndKeepsTheOther() async throws {
    try await withLegacyFixture { f in
        let first = LegacyImage(tags: ["example.com/x:1", "example.com/keep:1"], layers: [legacyLayer("first")])
        let second = LegacyImage(tags: ["example.com/x:1"], layers: [legacyLayer("second")])
        let third = LegacyImage(tags: ["example.com/gone:1"], layers: [legacyLayer("third")])
        let fourth = LegacyImage(tags: ["example.com/gone:1"], layers: [legacyLayer("fourth")])
        let response = try await f.upload(try legacyClassicArchive([first, second, third, fourth]))
        #expect(response.status == 200)
        // One native load per image. `x:1` belongs to the second image, `gone:1` to the
        // fourth, and the third stays loaded without a name, as `AddTag` leaves the replaced image.
        #expect(await f.runtime.loadedImageArchives.count == 4)
        let layouts = [
            try await f.layout(0), try await f.layout(1), try await f.layout(2), try await f.layout(3),
        ]
        let digests = layouts.map { $0.index["manifests"].array[0]["digest"].string }
        #expect(layouts[0].names == ["example.com/keep:1"])
        #expect(layouts[1].names == ["example.com/x:1"])
        #expect(layouts[2].names == [untaggedCommitRepository + "@" + digests[2]])
        #expect(layouts[3].names == ["example.com/gone:1"])
        #expect(await f.runtime.tagCalls.isEmpty)
        #expect(response.stream.contains("Loaded image: example.com/x:1\nLoaded image: example.com/keep:1\n"))
    }
}

@Test func legacyLoadDecodesCompressedLayersAndUploads() async throws {
    try await withLegacyFixture { f in
        let gzipLayer = legacyLayer("gzip")
        let bzipLayer = legacyLayer("bzip2")
        let image = LegacyImage(
            tags: ["example.com/compressed:1"], layers: [gzipLayer, bzipLayer],
            stored: [
                try await compress(gzipLayer, with: "/usr/bin/gzip", in: f.directory),
                try await compress(bzipLayer, with: "/usr/bin/bzip2", in: f.directory),
            ])
        let plain = try legacyClassicArchive([image])
        #expect(try #require(image.stored)[0] != gzipLayer)
        // Compressed layers, and the whole upload compressed as `docker load` sends it.
        for body in [plain, try await compress(plain, with: "/usr/bin/gzip", in: f.directory)] {
            let response = try await f.upload(body)
            #expect(response.status == 200, "\(response.lines)")
        }
        for position in 0..<2 {
            let loaded = try await f.layout(position)
            let manifest = try loaded.manifest(0)
            #expect(try loaded.blob(manifest["layers"].array[0]["digest"].string) == gzipLayer)
            #expect(try loaded.blob(manifest["layers"].array[1]["digest"].string) == bzipLayer)
            #expect(manifest["layers"].array.allSatisfy { $0["mediaType"] == "application/vnd.oci.image.layer.v1.tar" })
        }
        // The diff ID is the digest of the decoded tar, never of the stored bytes.
        let compressedOnly = try await compress(gzipLayer, with: "/usr/bin/gzip", in: f.directory)
        let mismatched = try await f.upload(
            try legacyClassicArchive([
                LegacyImage(tags: ["example.com/c:1"], layers: [legacyLayer("x")], stored: [compressedOnly])
            ]))
        #expect(mismatched.status == 400)
        #expect(mismatched.stream.isEmpty)
    }
}

extension Gateway {
    fileprivate func legacyTestEvents() -> AsyncStream<JSON> {
        let (events, continuation) = AsyncStream<JSON>.makeStream(bufferingPolicy: .bufferingOldest(16))
        subscribers[newID()] = EventSubscriber(include: { _ in true }, continuation: continuation)
        return events
    }
}

@Test func legacyLoadMatchesManifestFieldNamesWithoutRegardToCase() async throws {
    try await withLegacyFixture { f in
        let lower = #"[{"config":"config.json","repotags":["example.com/app:v1"],"layers":["a/layer.tar"]}]"#
        let response = try await f.upload(rejected(lower))
        #expect(response.status == 200, "\(response.lines)")
        #expect(response.stream == loading + "Loaded image: example.com/app:v1\n")
    }
}

@Test func legacyLoadQuietOmitsOnlyTheProgressLine() async throws {
    try await withLegacyFixture { f in
        let archive = try legacyClassicArchive([LegacyImage(tags: ["example.com/q:1"], layers: [legacyLayer("q")])])
        #expect(try await f.upload(archive, query: "?quiet=true").stream == "Loaded image: example.com/q:1\n")
        #expect(
            try await f.upload(archive, query: "?quiet=false").stream == loading + "Loaded image: example.com/q:1\n")
        let bare = try legacyClassicArchive([LegacyImage(tags: [], layers: [legacyLayer("q")])])
        let digest = try await f.upload(bare, query: "?quiet=1")
        #expect(digest.stream.hasPrefix("Loaded image ID: sha256:") && !digest.stream.contains("Loading"))
    }
}

@Test func archivesWithAnOCILayoutTakeTheOCIPathEvenWithAManifest() async throws {
    try await withLegacyFixture { f in
        // A manifest.json that conversion would reject is never read.
        let both = imageLoadArchive(blob: "kept").dropLast(1024) + tarEntry(name: "manifest.json", content: "{")
        let response = try await f.upload(both)
        #expect(response.status == 200, "\(response.lines)")
        #expect(response.stream == loading + "Loaded image: docker.io/library/loaded:latest\n")
        let loaded = try await f.layout()
        #expect(loaded.index["manifests"].array[0]["digest"] == "sha256:fixture")
        #expect(try Data(contentsOf: URL(fileURLWithPath: loaded.root + "/blobs/sha256/fixture")) == Data("kept".utf8))
        #expect(try Data(contentsOf: URL(fileURLWithPath: loaded.root + "/manifest.json")) == Data("{".utf8))
    }
}

private struct Rejection {
    let label: String
    let body: Data
    let status: Int
    let message: String
}

private let rejectedLayer = legacyLayer("rejected")
private let rejectedConfig = (try? legacyConfig(layers: [rejectedLayer])) ?? Data()
private let rejectedManifest = #"[{"Config":"config.json","RepoTags":["example.com/app:v1"],"Layers":["a/layer.tar"]}]"#

private func rejected(
    _ manifest: String = rejectedManifest, config: Data? = nil, layer: Data? = nil, files: Bool = true,
    extra: [Data] = []
) -> Data {
    var entries: [Data] = []
    if files {
        entries.append(rootfsTarEntry("config.json", content: config ?? rejectedConfig))
        entries.append(rootfsTarEntry("a/layer.tar", content: layer ?? rejectedLayer))
    }
    return rootfsTar(entries + extra + [rootfsTarEntry("manifest.json", content: Data(manifest.utf8))])
}

private func manifestForTags(_ tags: [String], layers: String = #"["a/layer.tar"]"#) -> String {
    let list = tags.map { "\"\($0)\"" }.joined(separator: ",")
    return #"[{"Config":"config.json","RepoTags":[\#(list)],"Layers":\#(layers)}]"#
}

private func linkedLayer(_ target: String, extra: [Data] = []) -> Data {
    rejected(
        manifestForTags(["example.com/app:v1"], layers: #"["b/layer.tar"]"#),
        extra: [rootfsTarEntry("b/layer.tar", type: 50, link: target)] + extra)
}

@Test func legacyLoadRejectsMalformedArchivesBeforeAnyNativeCall() async throws {
    let wrongLayers = try legacyConfig(layers: [legacyLayer("different")])
    let tooMuchHistory = try legacyConfig(
        layers: [rejectedLayer], history: [["created_by": "one"], ["created_by": "two"]])
    func config(_ text: String) -> Data { Data(text.utf8) }
    let cases = [
        Rejection(
            label: "manifest too large", body: rejected(String(repeating: " ", count: (8 << 20) + 1)), status: 400,
            message: "manifest.json is larger than 8 MiB"),
        Rejection(
            label: "config too large", body: rejected(config: Data(count: (8 << 20) + 1)), status: 400,
            message: "image config is larger than 8 MiB"),
        Rejection(label: "manifest is not JSON", body: rejected("{"), status: 400, message: "not valid JSON"),
        Rejection(label: "null manifest", body: rejected("null"), status: 400, message: "cannot be null"),
        Rejection(label: "object manifest", body: rejected("{}"), status: 400, message: "must be a list"),
        Rejection(label: "empty manifest", body: rejected("[]"), status: 400, message: "lists no images"),
        Rejection(label: "entry not an object", body: rejected("[1]"), status: 400, message: "need a Config"),
        Rejection(
            label: "config not a string", body: rejected(#"[{"Config":1}]"#), status: 400, message: "need a Config"),
        Rejection(
            label: "RepoTags not strings", body: rejected(#"[{"Config":"config.json","RepoTags":[1],"Layers":[]}]"#),
            status: 400, message: "RepoTags must be a list of strings"),
        Rejection(
            label: "layer count", body: rejected(#"[{"Config":"config.json","Layers":[]}]"#), status: 400,
            message: "layers length mismatch: expected 0, got 1"),
        Rejection(
            label: "missing config",
            body: rejected(
                files: false,
                extra: [
                    rootfsTarEntry("a/layer.tar", content: rejectedLayer)
                ]), status: 400, message: "is not a regular file"),
        Rejection(
            label: "missing layer",
            body: rejected(files: false, extra: [rootfsTarEntry("config.json", content: rejectedConfig)]),
            status: 400, message: "layer a/layer.tar is not a regular file"),
        Rejection(
            label: "config escapes",
            body: rejected(manifestForTags([]).replacingOccurrences(of: "config.json", with: "../config.json")),
            status: 400, message: "not a relative path inside the archive"),
        Rejection(
            label: "absolute layer", body: rejected(manifestForTags([], layers: #"["/a/layer.tar"]"#)), status: 400,
            message: "not a relative path inside the archive"),
        Rejection(
            label: "config not JSON", body: rejected(config: config("nope")), status: 400, message: "not valid JSON"),
        Rejection(label: "no rootfs", body: rejected(config: config("{}")), status: 400, message: "no RootFS key"),
        Rejection(
            label: "bad diff ID",
            body: rejected(config: config(#"{"rootfs":{"type":"layers","diff_ids":["sha256:abc"]}}"#)), status: 400,
            message: "invalid diffID \"sha256:abc\""),
        Rejection(
            label: "diff ID mismatch", body: rejected(config: wrongLayers), status: 400,
            message: "invalid diffID for layer 0: expected"),
        Rejection(
            label: "windows image",
            body: rejected(
                config: try legacyConfig(layers: [rejectedLayer], os: "windows")), status: 400,
            message: "cannot load windows image on linux"),
        Rejection(
            label: "history", body: rejected(config: tooMuchHistory), status: 400, message: "too many non-empty layers"),
        Rejection(
            label: "no tag", body: rejected(manifestForTags(["alpine"])), status: 400, message: "invalid tag \"alpine\""
        ),
        Rejection(
            label: "digest tag",
            body: rejected(manifestForTags(["alpine:3@sha256:" + String(repeating: "a", count: 64)])),
            status: 400, message: "invalid tag"),
        Rejection(
            label: "uppercase", body: rejected(manifestForTags(["Example.com/App:1"])), status: 400,
            message: "must be lowercase"),
        Rejection(
            label: "zstd layer", body: rejected(layer: Data([0x28, 0xb5, 0x2f, 0xfd, 0, 0, 0, 0])), status: 501,
            message: "zstd"),
        Rejection(
            label: "layer is not a tar", body: rejected(layer: Data("not a tar".utf8)), status: 400,
            message: "layer a/layer.tar:"),
        Rejection(
            label: "hardlink entry", body: rejected(extra: [rootfsTarEntry("h", type: 49, link: "a/layer.tar")]),
            status: 501, message: "archive links and special files"),
        Rejection(
            label: "v1 repositories only",
            body: rootfsTar([
                rootfsTarEntry("abc/json", content: Data("{}".utf8)),
                rootfsTarEntry("abc/layer.tar", content: rejectedLayer),
                rootfsTarEntry("repositories", content: Data(#"{"example.com/app":{"v1":"abc"}}"#.utf8)),
            ]), status: 501, message: "Docker v1 image archives"),
    ]
    try await withLegacyFixture { f in
        for item in cases {
            let response = try await f.upload(item.body)
            #expect(response.status == item.status, "\(item.label): \(response.lines)")
            let text = response.lines.map { $0["message"].string + $0["error"].string }.joined()
            #expect(text.contains(item.message), "\(item.label): \(text)")
            #expect(response.stream.isEmpty, "\(item.label)")
        }
        #expect(await f.runtime.loadedImageArchives.isEmpty)
        #expect(f.stagedDirectories.isEmpty)
    }
}

@Test func legacyLoadResolvesASymlinkOnlyToARegularFileInsideTheArchive() async throws {
    let cases = [
        Rejection(
            label: "outside", body: linkedLayer("../../outside"), status: 400, message: "points outside the archive"),
        Rejection(
            label: "deep outside", body: linkedLayer("../a/../../../etc/hosts"), status: 400,
            message: "points outside the archive"),
        Rejection(
            label: "absolute", body: linkedLayer("/etc/hosts"), status: 400, message: "points outside the archive"),
        Rejection(label: "empty target", body: linkedLayer(""), status: 400, message: "not a regular file"),
        Rejection(label: "directory", body: linkedLayer("../a"), status: 400, message: "is not a regular file"),
        Rejection(label: "its own directory", body: linkedLayer("."), status: 400, message: "is not a regular file"),
        Rejection(
            label: "missing", body: linkedLayer("../nowhere/layer.tar"), status: 400, message: "is not a regular file"),
        Rejection(
            label: "chain",
            body: linkedLayer(
                "../c/layer.tar", extra: [rootfsTarEntry("c/layer.tar", type: 50, link: "../a/layer.tar")]),
            status: 400, message: "points to another symlink"),
        Rejection(
            label: "entry beneath a link",
            body: linkedLayer("../a/layer.tar", extra: [rootfsTarEntry("b/layer.tar/inner", content: Data("x".utf8))]),
            status: 400, message: "duplicate or invalid archive entry"),
        Rejection(
            label: "link over a file",
            body: linkedLayer("../a/layer.tar", extra: [rootfsTarEntry("a/layer.tar", type: 50, link: "x")]),
            status: 400, message: "duplicate or invalid archive entry"),
        Rejection(
            label: "directory link",
            body: rejected(
                manifestForTags([], layers: #"["d/layer.tar"]"#),
                extra: [rootfsTarEntry("d", type: 50, link: "a")]),
            status: 400, message: "is not a regular file"),
    ]
    try await withLegacyFixture { f in
        for item in cases {
            let response = try await f.upload(item.body)
            #expect(response.status == item.status, "\(item.label): \(response.lines)")
            let text = response.lines.map { $0["message"].string }.joined()
            #expect(text.contains(item.message), "\(item.label): \(text)")
        }
        // A link to the one regular layer is the accepted shape.
        let accepted = try await f.upload(linkedLayer("../a/layer.tar"))
        #expect(accepted.status == 200)
        #expect(await f.runtime.loadedImageArchives.count == 1)
        #expect(f.stagedDirectories.isEmpty)
    }
}

@Test func legacyLoadBoundsWhatOneManifestCanAsk() async throws {
    func entries(_ count: Int, tags: Int) -> String {
        let one = (0..<count).map { image in
            let names = (0..<tags).map { "\"example.com/n\(image)t\($0):v\"" }.joined(separator: ",")
            return #"{"Config":"config.json","RepoTags":[\#(names)],"Layers":["a/layer.tar"]}"#
        }
        return "[" + one.joined(separator: ",") + "]"
    }
    try await withLegacyFixture { f in
        let images = try await f.upload(rejected(entries(maxLegacyImages + 1, tags: 0)))
        #expect(images.status == 400)
        #expect(images.lines.map { $0["message"].string }.joined().contains("lists more than"))
        let references = try await f.upload(rejected(entries(maxLegacyImages, tags: 5)))
        #expect(references.status == 400)
        #expect(references.lines.map { $0["message"].string }.joined().contains("names more than"))
        #expect(await f.runtime.loadedImageArchives.isEmpty)
        // The same image listed many times is one config, one layer and one manifest.
        let many = try await f.upload(rejected(entries(64, tags: 1)))
        #expect(many.status == 200, "\(many.lines)")
        #expect(try await f.layout().blobNames.count == 3)
    }
}
