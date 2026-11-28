import CryptoKit
import Foundation
import Testing

@testable import DockAirCore

private func sha256Hex(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

/// A Docker 25 style OCI layout: two images sharing a layer, the first saved
/// under two tags and once more without a name, as one descriptor each.
private struct SplitLayout {
    var blobs: [String: String] = [:]
    var manifestA = ""
    var manifestB = ""
    let layer = "shared layer"
    let configA = #"{"architecture":"arm64","os":"linux","config":{"Env":["A=1"]}}"#
    let configB = #"{"architecture":"arm64","os":"linux","config":{"Env":["B=1"]}}"#
    let unreachable = "a blob no descriptor reaches"

    init() {
        for blob in [layer, configA, configB, unreachable] { blobs[sha256Hex(blob)] = blob }
        manifestA = manifest(config: configA)
        manifestB = manifest(config: configB)
        blobs[sha256Hex(manifestA)] = manifestA
        blobs[sha256Hex(manifestB)] = manifestB
    }

    private func manifest(config: String) -> String {
        #"{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","#
            + #""config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"sha256:\#(sha256Hex(config))","size":\#(config.utf8.count)},"#
            + #""layers":[{"mediaType":"application/vnd.oci.image.layer.v1.tar","digest":"sha256:\#(sha256Hex(layer))","size":\#(layer.utf8.count)},"#
            // A layer this save left out, as for another platform: not linked, left to Apple's loader.
            + #"{"mediaType":"application/vnd.oci.image.layer.v1.tar","digest":"sha256:\#(String(repeating: "0", count: 64))","size":1}]}"#
    }

    func descriptor(_ manifest: String, name: String?) -> String {
        let annotations =
            name.map {
                #","annotations":{"io.containerd.image.name":"\#($0)","org.opencontainers.image.ref.name":"tag"}"#
            } ?? ""
        return
            #"{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:\#(sha256Hex(manifest))","size":\#(manifest.utf8.count)\#(annotations)}"#
    }

    var index: String {
        let manifests = [
            descriptor(manifestA, name: "docker.io/library/split:1"),
            descriptor(manifestA, name: "docker.io/library/split:2"),
            descriptor(manifestB, name: "docker.io/library/other:1"),
            descriptor(manifestA, name: nil),
            descriptor(manifestA, name: "docker.io/library/split:1"),
        ]
        return #"{"schemaVersion":2,"manifests":[\#(manifests.joined(separator: ","))]}"#
    }

    func archive(index: String? = nil) -> Data {
        var data =
            tarEntry(name: "oci-layout", content: #"{"imageLayoutVersion":"1.0.0"}"#, end: false)
            + tarEntry(name: "index.json", content: index ?? self.index, end: false)
        let sorted = blobs.sorted { $0.key < $1.key }
        for (offset, blob) in sorted.enumerated() {
            data += tarEntry(name: "blobs/sha256/" + blob.key, content: blob.value, end: offset == sorted.count - 1)
        }
        return data
    }
}

/// The index and blob names of one archive the native loader received.
private func loadedLayout(_ archive: Data, in directory: String) throws -> (index: JSON, blobs: Set<String>) {
    let contents = directory + "/" + UUID().uuidString
    try privateDirectory(contents)
    try extractBuild(archive, to: contents)
    let index = try JSON.decode(Data(contentsOf: URL(fileURLWithPath: contents + "/index.json")))
    let blobs = try FileManager.default.contentsOfDirectory(atPath: contents + "/blobs/sha256")
    return (index, Set(blobs))
}

@Test func imageLoadSplitsAnOCIIndexIntoOneNativeLoadPerManifest() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.queueImageLoads([["docker.io/library/split:1"], ["docker.io/library/other:1"]])
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        let layout = SplitLayout()
        let archive = directory + "/split.tar"
        try layout.archive().write(to: URL(fileURLWithPath: archive))
        let loaded = try await docker.run(["image", "load", "--input", archive])
        let stdout = String(decoding: loaded.stdout, as: UTF8.self)
        #expect(loaded.code == 0, "\(stdout)\(String(decoding: loaded.stderr, as: UTF8.self))")
        let lines = stdout.split(separator: "\n").filter { $0.hasPrefix("Loaded image") }
        #expect(
            lines == [
                "Loaded image: docker.io/library/split:1", "Loaded image: docker.io/library/split:2",
                "Loaded image: docker.io/library/other:1",
            ])
        // One native load per distinct manifest; the unnamed and repeated descriptors add nothing.
        #expect(await runtime.imageCalls == ["load", "tag docker.io/library/split:2", "load"])
        #expect(await runtime.tagCalls.map(\.source) == ["docker.io/library/split:1"])
        let archives = await runtime.loadedImageArchives
        try #require(archives.count == 2)
        let first = try loadedLayout(archives[0], in: directory)
        let second = try loadedLayout(archives[1], in: directory)
        let original = try JSON.decode(Data(layout.index.utf8))["manifests"].array
        // Each first descriptor reaches Apple unchanged, alone in its index.
        #expect(first.index["manifests"].array == [original[0]])
        #expect(second.index["manifests"].array == [original[2]])
        #expect(first.blobs == [sha256Hex(layout.manifestA), sha256Hex(layout.configA), sha256Hex(layout.layer)])
        #expect(second.blobs == [sha256Hex(layout.manifestB), sha256Hex(layout.configB), sha256Hex(layout.layer)])
        await server.stop()
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: directory + "/state").allSatisfy {
                !$0.hasPrefix("archive-")
            })
    } catch {
        await server.stop()
        throw error
    }
}

@Test func imageLoadSplitRemovesWhatItCreatedWhenALaterLoadFails() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.queueImageLoads([["docker.io/library/split:1"], ["docker.io/library/other:1"]])
    await runtime.failImageLoadCall(2)
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    do {
        let archive = directory + "/split.tar"
        try SplitLayout().archive().write(to: URL(fileURLWithPath: archive))
        let result = try await ProcessRunner(binary: "/usr/bin/curl").run(
            [
                "--silent", "--show-error", "--unix-socket", server.socket,
                "--data-binary", "@" + archive, "http://localhost/v1.45/images/load?quiet=1",
            ], timeout: .seconds(10))
        let output = String(decoding: result.stdout, as: UTF8.self)
        #expect(output.contains("fixture image load failure"), "\(output)")
        #expect(!output.contains("Loaded image"))
        // Newest first: the tag, then the first image's loaded name.
        #expect(await runtime.deletedImages == ["docker.io/library/split:2", "docker.io/library/split:1"])
        #expect(await runtime.imageCalls == ["load", "tag docker.io/library/split:2", "load"])
    } catch {
        await server.stop()
        throw error
    }
    await server.stop()
}

@Test func imageLoadSplitRejectsAnIndexWithAnInvalidDigestBeforeNativeImport() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    let layout = SplitLayout()
    for digest in [
        "sha256:../../escape", "sha512:" + String(repeating: "a", count: 128),
        "sha256:" + String(repeating: "A", count: 64),
    ] {
        let index =
            #"{"schemaVersion":2,"manifests":[\#(layout.descriptor(layout.manifestA, name: "docker.io/library/split:1")),"#
            + #"{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"\#(digest)","size":1}]}"#
        let response = await gateway.handle(
            try Request(method: "POST", uri: "/images/load", body: layout.archive(index: index)))
        #expect(response.status == 400, "\(String(decoding: response.body, as: UTF8.self))")
    }
    #expect(await runtime.loadedImageArchives.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).allSatisfy { !$0.hasPrefix("archive-") })
}

@Test func buildImageExportWithSeveralTagsLoadsOneNativeImagePerManifest() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.queueImageLoads([["docker.io/library/split:1"], ["docker.io/library/other:1"]])
    let references = try await loadImageExport(SplitLayout().archive(), parent: directory, runtime: runtime)
    #expect(
        references.map(\.reference) == [
            "docker.io/library/split:1", "docker.io/library/split:2", "docker.io/library/other:1",
        ])
    #expect(await runtime.imageCalls == ["load", "tag docker.io/library/split:2", "load"])
    #expect(await runtime.loadedImageArchives.count == 2)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).allSatisfy { !$0.hasPrefix("archive-") })
}

@Test func buildImageExportRemovesWhatItCreatedWhenALaterLoadFails() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.queueImageLoads([["docker.io/library/split:1"], ["docker.io/library/other:1"]])
    await runtime.failImageLoadCall(2)
    await #expect(throws: (any Error).self) {
        _ = try await loadImageExport(SplitLayout().archive(), parent: directory, runtime: runtime)
    }
    #expect(await runtime.deletedImages == ["docker.io/library/split:2", "docker.io/library/split:1"])
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).allSatisfy { !$0.hasPrefix("archive-") })
}

@Test func nativeLayoutNameFollowsApplesAnnotationOrder() {
    let digest = "sha256:" + String(repeating: "a", count: 64)
    #expect(nativeLayoutName(["digest": .string(digest)]) == "untagged@" + digest)
    #expect(
        nativeLayoutName(["digest": .string(digest), "annotations": ["org.opencontainers.image.ref.name": "c"]]) == "c")
    #expect(
        nativeLayoutName([
            "digest": .string(digest),
            "annotations": ["org.opencontainers.image.ref.name": "c", "io.containerd.image.name": "b"],
        ]) == "b")
    #expect(
        nativeLayoutName([
            "digest": .string(digest),
            "annotations": [
                "org.opencontainers.image.ref.name": "c", "io.containerd.image.name": "b",
                "com.apple.containerization.image.name": "a",
            ],
        ]) == "a")
}

@Test func buildImageExportKeepsTheRootReturnedByImportWhenTheTagMoves() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let root: JSON = [
        "mediaType": "application/vnd.oci.image.index.v1+json",
        "digest": .string("sha256:" + sha256Hex("imported multi-platform index")), "size": 512,
    ]
    await runtime.setImportDescriptor(root)
    let images = try await loadImageExport(imageLoadArchive(), parent: directory, runtime: runtime)
    let loaded = try #require(images.first)
    #expect(loaded.descriptor == root)
    #expect(await runtime.image(loaded.reference)["configuration"]["descriptor"] != root)
}

@Test func failedBuildImportRetainsPreexistingReferences() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let existing = "docker.io/library/split:1"
    var image = fixtureImage
    image["buildReference"] = .string(existing)
    await runtime.addImage(image)
    await runtime.queueImageLoads([[existing], ["docker.io/library/other:1"]])
    await runtime.failImageLoadCall(2)
    await #expect(throws: (any Error).self) {
        _ = try await loadImageExport(SplitLayout().archive(), parent: directory, runtime: runtime)
    }
    #expect(await runtime.deletedImages == ["docker.io/library/split:2"])
}

@Test func buildImageExportInstallsAnExistingAliasFromItsReceiptWhenThePrimaryTagMoves() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let primary = "docker.io/library/split:1"
    let alias = "docker.io/library/split:2"
    var oldAlias = fixtureImage
    oldAlias["buildReference"] = .string(alias)
    await runtime.addImage(oldAlias)
    var movedPrimary = fixtureImage
    movedPrimary["configuration"]["descriptor"]["digest"] = .string("sha256:" + sha256Hex("concurrent build"))
    await runtime.setImageLookupOverrides([primary: movedPrimary])

    let original: JSON = [
        "digest": .string("sha256:" + sha256Hex("original native index")), "size": 512,
        "mediaType": "application/vnd.oci.image.index.v1+json",
        "annotations": ["org.opencontainers.image.description": "keep this"],
    ]
    await runtime.setImportDescriptor(original)
    await runtime.queueImageLoads([[primary], [alias]])
    let layout = SplitLayout()
    let descriptors = [primary, alias].map { layout.descriptor(layout.manifestA, name: $0) }
    let body = layout.archive(index: #"{"schemaVersion":2,"manifests":[\#(descriptors.joined(separator: ","))]}"#)
    let images = try await loadImageExport(body, parent: directory, runtime: runtime)

    #expect(images.map(\.reference) == [primary, alias])
    #expect(images.map { $0.descriptor?["digest"] } == [original["digest"], original["digest"]])
    #expect(await runtime.imageLookups.isEmpty)
    #expect(await runtime.tagCalls.isEmpty)
    #expect(await runtime.deletedImages.isEmpty)
    let archives = await runtime.loadedImageArchives
    try #require(archives.count == 2)
    let staged = try loadedLayout(archives[1], in: directory)
    let manifests = staged.index["manifests"].array
    try #require(manifests.count == 1)
    let aliasRoot = manifests[0]
    #expect(staged.blobs.isEmpty)
    #expect(nativeLayoutName(aliasRoot) == alias)
    #expect(aliasRoot["digest"] == original["digest"])
    #expect(aliasRoot["size"] == original["size"])
    #expect(aliasRoot["mediaType"] == original["mediaType"])
    #expect(aliasRoot["annotations"]["org.opencontainers.image.description"] == "keep this")
}
