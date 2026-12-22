import ContainerizationOCI
import Foundation

/// Writes the OCI layout for `docker save` from the content store.
///
/// A pull for one platform stores the complete source index but only that platform's content. Apple's
/// exporter then fails on the first absent blob (containerization 0.60.1, ImageStore+Export.swift).
/// Moby saves the index unchanged, which keeps the image ID, and leaves out the platforms it does not
/// have (v26.1.0 daemon/containerd/image_exporter.go:67, containerd's `WithSkipMissing`).
func archiveStoredImages(
    _ images: [(reference: String, root: Descriptor)], from store: any ContentStore, to archive: String
) async throws {
    let workspace = try ArchiveWorkspace(parent: (archive as NSString).deletingLastPathComponent)
    defer { withExtendedLifetime(workspace) {} }
    let staging = try stageImageLayout(in: workspace)
    var staged: Set<String> = []
    var manifests: [JSON] = []
    for (reference, root) in images {
        guard let blobs = try await completeBlobs(root, in: store) else {
            throw APIError(404, "no platform of image \(reference) is completely stored; pull it again")
        }
        for (digest, path) in blobs where staged.insert(digest).inserted {
            try Task.checkCancellation()
            // Clones on APFS. Deleting the image cannot remove the content from under `tar`.
            let blob = staging.blobs + "/" + (try layoutBlobName(digest))
            try FileManager.default.copyItem(at: path, to: URL(fileURLWithPath: blob))
        }
        manifests.append([
            "mediaType": .string(root.mediaType), "digest": .string(root.digest), "size": .integer(root.size),
            "annotations": [
                "com.apple.containerization.image.name": .string(reference),
                "io.containerd.image.name": .string(reference),
                "org.opencontainers.image.ref.name": .string(reference),
            ],
        ])
    }
    try JSON.object(["imageLayoutVersion": "1.0.0"]).data()
        .write(to: URL(fileURLWithPath: staging.layout + "/oci-layout"))
    try JSON.object(["schemaVersion": 2, "manifests": .array(manifests)]).data()
        .write(to: URL(fileURLWithPath: staging.layout + "/index.json"))
    let packed = try await packImageLayout(staging, in: workspace, timeout: .seconds(300))
    try FileManager.default.moveItem(atPath: packed, toPath: archive)
}

/// The stored files of everything `descriptor` reaches, by digest. An index needs one complete
/// manifest. A manifest needs all of its content; containerd would still save an incomplete one
/// without its content, but Apple's loader rejects that archive.
private func completeBlobs(_ descriptor: Descriptor, in store: any ContentStore) async throws -> [String: URL]? {
    let stored: (any Content)? = try await store.get(digest: descriptor.digest)
    guard let stored else { return nil }
    var blobs: [String: URL] = [descriptor.digest: stored.path]
    switch descriptor.mediaType {
    case MediaTypes.index, MediaTypes.dockerManifestList:
        let index: ContainerizationOCI.Index = try stored.decode()
        var complete = false
        for manifest in index.manifests {
            guard let children = try await completeBlobs(manifest, in: store) else { continue }
            complete = true
            blobs.merge(children) { first, _ in first }
        }
        return complete ? blobs : nil
    case MediaTypes.imageManifest, MediaTypes.dockerManifest:
        let manifest: Manifest = try stored.decode()
        for child in [manifest.config] + manifest.layers {
            let content: (any Content)? = try await store.get(digest: child.digest)
            guard let content else { return nil }
            blobs[child.digest] = content.path
        }
        return blobs
    default:
        return blobs
    }
}
