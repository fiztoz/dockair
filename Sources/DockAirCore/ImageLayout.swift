import CryptoKit
import Foundation

/// A native import can return the exact root it stored, even if another build immediately moves the tag.
public struct LoadedImage: Sendable {
    public let reference: String
    public let descriptor: JSON?
    public init(reference: String, descriptor: JSON?) {
        self.reference = reference
        self.descriptor = descriptor
    }
}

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

/// Tars a staged layout into `name` in the workspace, with no host metadata,
/// user or extended attributes, and returns its path.
func packImageLayout(
    _ staging: ImageLayoutStaging, in workspace: ArchiveWorkspace, name: String = "image.tar", timeout: Duration
) async throws -> String {
    let archive = workspace.directory + "/" + name
    _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(
        [
            "--format=pax", "--no-xattrs", "--no-acls", "--no-fflags", "--no-mac-metadata",
            "--uid", "0", "--gid", "0", "--numeric-owner",
            // Naming the entries avoids a "./" prefix, which Docker's archives do not have.
            "-cf", archive, "-C", staging.layout, "oci-layout", "index.json", "blobs",
        ], timeout: timeout)
    return archive
}

/// One image for one native load. Apple's `ImageStore.load` runs every
/// descriptor of an index into a single ingest directory and copies a blob that
/// is already in the content store into it, so a second descriptor that names
/// the same stored blob fails with "item with the same name already exists"
/// (containerization 0.60.1, `ImageStore+OCILayout.swift` lines 98-123 and
/// `ImageStore+Import.swift` line 201). Each image therefore gets its own
/// layout with exactly one descriptor. Additional names use its imported root.
struct NativeImageLoad: Sendable {
    /// A layout directory whose blobs are hard links to the shared ones.
    let layout: String
    /// The first is the index descriptor's name. Remaining names are aliases.
    let names: [String]
}

/// Loads the images one at a time, then applies each one's remaining names to
/// its imported root. Returns, per image, its native reference
/// followed by the names tagged onto it. On failure only newly introduced names
/// are eligible for cleanup. Replaced tags cannot be restored by Apple's loader.
func loadOneImagePerCall(
    _ loads: [NativeImageLoad], workspace: ArchiveWorkspace, runtime: any ContainerRuntime
) async throws -> [[LoadedImage]] {
    let existing = try await runtime.imageReferenceNames()
    var created: [(reference: String, digest: String?)] = []
    var loaded: [[LoadedImage]] = []
    do {
        for (number, item) in loads.enumerated() {
            try Task.checkCancellation()
            let staging = ImageLayoutStaging(layout: item.layout, blobs: item.layout + "/blobs/sha256")
            let archive = try await packImageLayout(
                staging, in: workspace, name: "image-\(number).tar", timeout: .seconds(300))
            try checkPackedSize(archive)
            let imported = try await runtime.loadImageDescriptions(from: archive)
            created += imported.map { ($0.reference, $0.descriptor?["digest"].optionalString) }
            try? FileManager.default.removeItem(atPath: archive)
            guard imported.count == 1, let image = imported.first else {
                throw APIError(502, "native image loader returned \(imported.count) images")
            }
            var names = imported
            for name in item.names.dropFirst() {
                try Task.checkCancellation()
                if let descriptor = image.descriptor {
                    let alias = try await loadImageAlias(
                        name, descriptor: descriptor, workspace: workspace, runtime: runtime)
                    created.append((alias.reference, alias.descriptor?["digest"].optionalString))
                    names.append(LoadedImage(reference: name, descriptor: alias.descriptor))
                } else {
                    let digest = try await runtime.tagWithIdentity(image.reference, target: name)
                    created.append((name, digest))
                    names.append(LoadedImage(reference: name, descriptor: nil))
                }
            }
            loaded.append(names)
        }
    } catch {
        for image in created.reversed() {
            let canonical = (try? runtime.normalizeImageReference(image.reference)) ?? image.reference
            guard !existing.contains(image.reference), !existing.contains(canonical) else { continue }
            if let expected = image.digest {
                let current = try? await runtime.image(image.reference)
                guard current?["configuration"]["descriptor"]["digest"].string == expected else { continue }
            }
            try? await runtime.deleteImage(image.reference)
        }
        throw error
    }
    return loaded
}

/// Apple's tag RPC takes a mutable source name. Its OCI loader instead accepts
/// an exact root and resolves the blobs already installed by the primary import.
private func loadImageAlias(
    _ name: String, descriptor: JSON, workspace: ArchiveWorkspace, runtime: any ContainerRuntime
) async throws -> LoadedImage {
    let reference = try runtime.normalizeImageReference(name)
    let aliasWorkspace = try ArchiveWorkspace(parent: workspace.directory)
    defer { withExtendedLifetime(aliasWorkspace) {} }
    let staging = try stageImageLayout(in: aliasWorkspace)
    var root = descriptor
    for key in [
        "com.apple.containerization.image.name", "io.containerd.image.name", "org.opencontainers.image.ref.name",
    ] {
        root["annotations"][key] = .string(reference)
    }
    try JSON.object(["imageLayoutVersion": "1.0.0"]).data()
        .write(to: URL(fileURLWithPath: staging.layout + "/oci-layout"))
    try JSON.object(["schemaVersion": 2, "manifests": [root]]).data()
        .write(to: URL(fileURLWithPath: staging.layout + "/index.json"))
    let archive = try await packImageLayout(staging, in: aliasWorkspace, timeout: .seconds(300))
    let imported = try await runtime.loadImageDescriptions(from: archive)
    guard imported.count == 1, let alias = imported.first, alias.reference == reference,
        let expected = descriptor["digest"].optionalString, alias.descriptor?["digest"].optionalString == expected
    else { throw APIError(502, "native image loader returned an unexpected export alias") }
    return alias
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
