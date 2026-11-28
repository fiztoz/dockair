import ContainerizationOCI
import Foundation
import Testing

@testable import DockAirCore

@Test func distributionInspectRejectsOversizedMetadataBeforeFetch() async throws {
    let root = Descriptor(
        mediaType: MediaTypes.index, digest: "sha256:" + String(repeating: "1", count: 64), size: (8 << 20) + 1)
    await #expect(throws: APIError.self) {
        try await distributionMetadata(root: root) { _ in
            Issue.record("oversized metadata was fetched")
            return Data()
        }
    }
}

@Test func distributionInspectRejectsSubstitutedPinnedRootBeforeFetching() async throws {
    let digest = "sha256:" + String(repeating: "1", count: 64)
    let root = Descriptor(mediaType: MediaTypes.index, digest: digest, size: 50)
    await #expect(throws: APIError.self) {
        try await distributionMetadata(root: root, pinnedDigest: "sha256:" + String(repeating: "2", count: 64)) { _ in
            Issue.record("substituted root reached the registry")
            return Data()
        }
    }
}

@Test func distributionInspectRejectsInvalidNamesAndMismatchedRegistryBeforeLookup() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(store: try Store(directory: directory), runtime: FixtureRuntime())
    let auth: JSON = ["username": "fixture", "password": "private-value", "serveraddress": "127.0.0.1:5222"]
    let header = try auth.data().base64EncodedString()
    for (ref, value) in [
        ("127.0.0.1:5223/team/image:tag", header), ("127.0.0.1:5222/team/image:tag", "invalid!"),
        ("sha256:" + String(repeating: "f", count: 64), ""), ("repo//image", ""),
    ] {
        let response = await gateway.handle(
            try Request(method: "GET", uri: "/v1.45/distribution/" + ref + "/json", headers: ["x-registry-auth": value])
        )
        #expect(response.status == 400)
        #expect(!String(decoding: response.body, as: UTF8.self).contains("private-value"))
    }
}

@Test func distributionInspectUsesIndexPlatformsWithoutFetchingChildImages() async throws {
    let linux: JSON = ["os": "linux", "architecture": "arm64", "variant": "v8"]
    let windows: JSON = ["os": "windows", "architecture": "amd64", "os.version": "10", "os.features": ["win32k"]]
    let bytes = try JSON.object(["schemaVersion": 2, "manifests": [["platform": linux], ["platform": windows], [:]]])
        .data()
    for media in [MediaTypes.index, MediaTypes.dockerManifestList] {
        let root = Descriptor(
            mediaType: media, digest: "sha256:" + String(repeating: "1", count: 64), size: Int64(bytes.count))
        let result = try await distributionMetadata(root: root) { descriptor in
            #expect(descriptor == root)
            return bytes
        }
        #expect(result["Platforms"] == [linux, windows])
        #expect(
            result["Descriptor"] == [
                "mediaType": .string(media), "digest": .string(root.digest), "size": .integer(root.size),
            ])
    }
}

@Test func distributionInspectReadsOnlyPlatformFromSingleManifestConfig() async throws {
    let platform: JSON = ["os": "linux", "architecture": "arm", "variant": "v7"]
    var image = platform
    image["config"] = ["Env": ["SHOULD_NOT_BE_PROJECTED"]]
    let bytes = try image.data()
    let config = Descriptor(
        mediaType: MediaTypes.imageConfig, digest: "sha256:" + String(repeating: "2", count: 64),
        size: Int64(bytes.count))
    let manifest = try JSON.object([
        "schemaVersion": 2, "config": JSON.encode(config), "layers": [["mediaType": "unused"]],
    ]).data()
    let root = Descriptor(
        mediaType: MediaTypes.imageManifest, digest: "sha256:" + String(repeating: "3", count: 64),
        size: Int64(manifest.count))
    let data = try await distributionMetadata(root: root) { desc in
        if desc == root { return manifest }
        #expect(desc == config)
        return bytes
    }
    #expect(data["Platforms"] == [platform])
    let missingConfig = try await distributionMetadata(root: root) { desc in
        if desc == root { return manifest }
        throw APIError(404, "missing config")
    }
    #expect(missingConfig["Descriptor"] == data["Descriptor"])
    #expect(missingConfig["Platforms"] == [])
}
