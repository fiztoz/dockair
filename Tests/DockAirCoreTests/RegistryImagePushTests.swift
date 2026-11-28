import ContainerizationOCI
import Foundation
import Testing

@testable import DockAirCore

@Test func registryPushRefusesToRewriteAPinnedOrEmptyIndex() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try LocalContentStore(path: URL(fileURLWithPath: directory))
    let absent = "sha256:" + String(repeating: "a", count: 64)
    let media = "application/vnd.oci.image.index.v1+json"
    let index: JSON = [
        "schemaVersion": 2, "mediaType": .string(media),
        "manifests": [
            [
                "mediaType": "application/vnd.oci.image.manifest.v1+json", "digest": .string(absent), "size": 15,
                "platform": ["os": "linux", "architecture": "arm64"],
            ]
        ],
    ]
    let bytes = try index.data()
    let blob = try writeBlob(bytes, blobs: directory + "/blobs/sha256")
    let descriptor = Descriptor(mediaType: media, digest: blob.digest, size: blob.size)
    let repo = "127.0.0.1:1/test/image"
    let client = try RegistryClient(reference: repo + ":test")
    for (name, reason) in [
        (repo + "@" + blob.digest, "cannot narrow a digest-pinned image index"),
        (repo + ":test", "none of the image's manifests are available locally"),
    ] {
        do {
            _ = try await pushRegistryImage(
                Reference.parse(name), root: descriptor, contentStore: store, client: client)
            Issue.record("unexpected publication of a partial image")
        } catch let error as RegistryPushRefusal {
            #expect(error.rawValue == reason)
        }
    }
}
