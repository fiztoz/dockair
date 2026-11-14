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
