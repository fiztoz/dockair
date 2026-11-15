import CryptoKit
import Foundation

/// Directories of the OCI layout that commit and import assemble inside an
/// `ArchiveWorkspace` before Apple's loader reads it.
struct ImageLayoutStaging: Sendable {
    let layout: String
    let blobs: String
}

func stageImageLayout(in workspace: ArchiveWorkspace) throws -> ImageLayoutStaging {
    let layout = workspace.directory + "/layout"
    let blobs = layout + "/blobs/sha256"
    try FileManager.default.createDirectory(atPath: blobs, withIntermediateDirectories: true)
    return ImageLayoutStaging(layout: layout, blobs: blobs)
}

/// Writes the config, manifest, index and tar of a one-layer OCI layout whose
/// layer is already staged in `staging.blobs`; returns the archive path to load.
/// `image` is the complete OCI image configuration, including its `rootfs`.
/// Without a `reference` the image gets a dangling digest-only name.
func archiveSingleLayerImage(
    image: JSON, layer: (digest: String, size: Int64), reference: String?, staging: ImageLayoutStaging,
    workspace: ArchiveWorkspace
) async throws -> String {
    let configBlob = try writeBlob(try image.data(), blobs: staging.blobs)
    let manifest: JSON = [
        "schemaVersion": 2, "mediaType": "application/vnd.oci.image.manifest.v1+json",
        "config": [
            "mediaType": "application/vnd.oci.image.config.v1+json", "digest": .string(configBlob.digest),
            "size": .integer(configBlob.size),
        ],
        "layers": [
            [
                "mediaType": "application/vnd.oci.image.layer.v1.tar", "digest": .string(layer.digest),
                "size": .integer(layer.size),
            ]
        ],
    ]
    let manifestBlob = try writeBlob(try manifest.data(), blobs: staging.blobs)
    let name = reference ?? (untaggedCommitRepository + "@" + manifestBlob.digest)
    let annotations: JSON = [
        "org.opencontainers.image.ref.name": .string(name), "io.containerd.image.name": .string(name),
        "com.apple.containerization.image.name": .string(name),
    ]
    var descriptor: JSON = [
        "mediaType": "application/vnd.oci.image.manifest.v1+json", "digest": .string(manifestBlob.digest),
        "size": .integer(manifestBlob.size), "annotations": annotations,
        "platform": ["architecture": image["architecture"], "os": image["os"]],
    ]
    if image["variant"] != .null { descriptor["platform"]["variant"] = image["variant"] }
    try JSON.object(["imageLayoutVersion": "1.0.0"]).data()
        .write(to: URL(fileURLWithPath: staging.layout + "/oci-layout"))
    try JSON.object(["schemaVersion": 2, "manifests": [descriptor]]).data()
        .write(to: URL(fileURLWithPath: staging.layout + "/index.json"))
    return try await packImageLayout(staging, in: workspace, timeout: .seconds(600))
}

/// Tars a staged layout into `name` in the workspace, with no host metadata or
/// extended attributes, and returns its path.
func packImageLayout(
    _ staging: ImageLayoutStaging, in workspace: ArchiveWorkspace, name: String = "image.tar", timeout: Duration
) async throws -> String {
    let archive = workspace.directory + "/" + name
    _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(
        [
            "--format=pax", "--no-xattrs", "--no-acls", "--no-fflags", "--no-mac-metadata",
            "-cf", archive, "-C", staging.layout, ".",
        ], timeout: timeout)
    return archive
}

/// One image for one native load. Apple's `ImageStore.load` runs every
/// descriptor of an index into a single ingest directory and copies a blob that
/// is already in the content store into it, so a second descriptor that names
/// the same stored blob fails with "item with the same name already exists"
/// (containerization 0.54.0, `ImageStore+OCILayout.swift` lines 80-89 and
/// `ImageStore+Import.swift` lines 185-196). Each image therefore gets its own
/// layout with exactly one descriptor, and its other names are applied by tag.
struct NativeImageLoad: Sendable {
    /// A layout directory whose blobs are hard links to the shared ones.
    let layout: String
    /// The first is the index descriptor's name; the rest are applied by tag.
    let names: [String]
}

/// Loads the images one at a time, then applies each one's remaining names with
/// the runtime's tag operation. Returns, per image, its native reference
/// followed by the names tagged onto it. On any failure it removes the names
/// this request created; a tag it replaced in the store cannot be restored.
func loadOneImagePerCall(
    _ loads: [NativeImageLoad], workspace: ArchiveWorkspace, runtime: any ContainerRuntime
) async throws -> [[String]] {
    var created: [String] = []
    var loaded: [[String]] = []
    do {
        for (number, item) in loads.enumerated() {
            try Task.checkCancellation()
            let staging = ImageLayoutStaging(layout: item.layout, blobs: item.layout + "/blobs/sha256")
            let archive = try await packImageLayout(
                staging, in: workspace, name: "image-\(number).tar", timeout: .seconds(300))
            try checkPackedSize(archive)
            let references = try await runtime.loadImages(from: archive)
            created += references
            try? FileManager.default.removeItem(atPath: archive)
            guard references.count == 1 else {
                throw APIError(502, "native image loader returned \(references.count) images")
            }
            var names = references
            for name in item.names.dropFirst() {
                try await runtime.tag(references[0], target: name)
                created.append(name)
                names.append(name)
            }
            loaded.append(names)
        }
    } catch {
        for name in created.reversed() { try? await runtime.deleteImage(name) }
        throw error
    }
    return loaded
}

/// Hashes a staged file in bounded chunks and renames it to its blob path. A
/// blob that already exists has the same content, so the staged copy is dropped.
func moveIntoBlobs(_ path: String, blobs: String) throws -> (digest: String, size: Int64) {
    let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    var hasher = SHA256()
    var size: Int64 = 0
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
        hasher.update(data: chunk)
        size += Int64(chunk.count)
    }
    let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
    if FileManager.default.fileExists(atPath: blobs + "/" + hex) {
        try FileManager.default.removeItem(atPath: path)
    } else {
        try FileManager.default.moveItem(atPath: path, toPath: blobs + "/" + hex)
    }
    return ("sha256:" + hex, size)
}

func writeBlob(_ data: Data, blobs: String) throws -> (digest: String, size: Int64) {
    let hex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    try data.write(to: URL(fileURLWithPath: blobs + "/" + hex))
    return ("sha256:" + hex, Int64(data.count))
}
