import Darwin
import Foundation

/// One image of a classic archive, as `docker load` reports it.
struct LegacyLoadedImage: Equatable, Sendable {
    /// The native image ID: the digest of the OCI manifest written for it.
    let id: String
    /// Familiar references (`alpine:3.22`) from `RepoTags`, in archive order.
    let tags: [String]
}

/// Upper bounds on what one `manifest.json` may ask for, so a small manifest
/// cannot expand into an unbounded index.
let maxLegacyImages = 1024
let maxLegacyReferences = 4096
private let maxLegacyControlBytes = 8 << 20

/// Whether an extracted archive is in the classic Docker format: a
/// `manifest.json` and no OCI layout. An OCI layout always wins, because
/// Docker 25 and later write it beside `manifest.json`. An archive with only
/// `repositories` is the Docker v1 format (`legacyLoad` in Moby), which this
/// gateway does not convert.
func isLegacyImageArchive(_ directory: String) throws -> Bool {
    func exists(_ name: String) -> Bool {
        var info = stat()
        return lstat(directory + "/" + name, &info) == 0
    }
    if exists("oci-layout") || exists("index.json") { return false }
    if exists("manifest.json") { return true }
    if exists("repositories") {
        throw unsupported(
            "Docker v1 image archives (a repositories file without manifest.json); save the image again with Docker 1.10 or later"
        )
    }
    return false
}

/// Go's decoder matches a field name exactly first, then ignoring case.
private func goField(_ object: JSON, _ name: String) -> JSON {
    if let value = object.object[name] { return value }
    return object.object.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value ?? .null
}

private func stringList(_ value: JSON, _ what: String) throws -> [String] {
    if case .null = value { return [] }
    guard case .array(let items) = value, items.allSatisfy({ if case .string = $0 { true } else { false } }) else {
        throw invalid("\(what) must be a list of strings")
    }
    return items.map(\.string)
}

/// Files of a classic archive, addressed by the names its manifest uses. Moby
/// resolves them with `FollowSymlinkInScope`; nothing here follows a link on
/// disk. `extractBuild` never creates symlinks, so a name resolves to a link
/// recorded from the tar, whose target is applied by text, and the result must
/// be an ordinary file the extractor wrote.
private struct LegacyArchiveFiles {
    let directory: String
    let symlinks: [String: String]

    /// Lexical `Clean` of a relative path; nil when it climbs out of the archive.
    private func clean(_ parts: [Substring]) -> String? {
        var result: [Substring] = []
        for part in parts where !part.isEmpty && part != "." {
            if part == ".." {
                guard result.popLast() != nil else { return nil }
            } else {
                result.append(part)
            }
        }
        return result.joined(separator: "/")
    }

    /// The path of the regular file `name` refers to, directly or through one
    /// symlink. A path in `consumed` was a regular file until conversion moved it.
    func resolve(_ name: String, _ what: String, consumed: Set<String> = []) throws -> String {
        guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\0"), name.utf8.count <= 4096,
            var path = clean(name.split(separator: "/", omittingEmptySubsequences: false))
        else { throw invalid("\(what) \(name.prefix(120)) is not a relative path inside the archive") }
        if let target = symlinks[path] {
            let parent = Array(path.split(separator: "/").dropLast())
            guard !target.hasPrefix("/"), !target.contains("\0"),
                let resolved = clean(parent + target.split(separator: "/", omittingEmptySubsequences: false))
            else { throw invalid("symlink \(path) points outside the archive") }
            guard symlinks[resolved] == nil else { throw invalid("symlink \(path) points to another symlink") }
            path = resolved
        }
        if consumed.contains(path) { return path }
        var info = stat()
        guard lstat(directory + "/" + path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw invalid("\(what) \(name.prefix(120)) is not a regular file in the archive")
        }
        return path
    }

    func read(_ path: String, _ what: String) throws -> Data {
        var info = stat()
        guard lstat(directory + "/" + path, &info) == 0 else { throw invalid("cannot read \(what)") }
        guard info.st_size <= maxLegacyControlBytes else { throw invalid("\(what) is larger than 8 MiB") }
        return try Data(contentsOf: URL(fileURLWithPath: directory + "/" + path))
    }
}

private struct LegacyManifestEntry {
    let config: String
    let tags: [String]
    let layers: [String]
}

/// `manifest.json` as Moby's `manifestItem` decoder reads it. Unknown fields,
/// including `Parent` and `LayerSources`, are ignored.
private func legacyManifestEntries(_ data: Data) throws -> [LegacyManifestEntry] {
    let manifest: JSON
    do { manifest = try JSON.decode(data) } catch { throw invalid("manifest.json is not valid JSON") }
    if case .null = manifest { throw invalid("invalid manifest, manifest cannot be null (but can be [])") }
    guard case .array(let items) = manifest else { throw invalid("manifest.json must be a list of images") }
    // Moby accepts [] and loads nothing; there is no native image to hand over.
    guard !items.isEmpty else { throw invalid("manifest.json lists no images") }
    guard items.count <= maxLegacyImages else {
        throw invalid("manifest.json lists more than \(maxLegacyImages) images")
    }
    return try items.map { item in
        guard case .object = item, case .string(let config) = goField(item, "Config") else {
            throw invalid("manifest.json entries need a Config file name")
        }
        return LegacyManifestEntry(
            config: config, tags: try stringList(goField(item, "RepoTags"), "RepoTags"),
            layers: try stringList(goField(item, "Layers"), "Layers"))
    }
}

private struct LegacyConfig {
    let blob: (digest: String, size: Int64)
    let diffIDs: [String]
    let os: String
    let architecture: String
    let variant: String
}

/// `image.NewFromJSON`, `CheckOS` and the history check of `store.Create`.
private func legacyConfig(_ data: Data, name: String, blobs: String) throws -> LegacyConfig {
    let config: JSON
    do { config = try JSON.decode(data) } catch { throw invalid("image config \(name.prefix(120)) is not valid JSON") }
    guard case .object = config, case .object = goField(config, "rootfs") else {
        throw invalid("invalid image JSON, no RootFS key")
    }
    let rootfs = goField(config, "rootfs")
    let diffIDs = try stringList(goField(rootfs, "diff_ids"), "diff_ids")
    for diffID in diffIDs where diffID.range(of: #"^sha256:[0-9a-f]{64}$"#, options: .regularExpression) == nil {
        throw invalid("invalid diffID \"\(diffID.prefix(80))\" in image config")
    }
    let os = goField(config, "os").string
    guard os.isEmpty || os.caseInsensitiveCompare("linux") == .orderedSame else {
        throw invalid("cannot load \(os.prefix(40)) image on linux")
    }
    let history = goField(config, "history").array
    guard history.filter({ !goField($0, "empty_layer").bool }).count <= diffIDs.count else {
        throw invalid("too many non-empty layers in History section")
    }
    return LegacyConfig(
        blob: try writeBlob(data, blobs: blobs), diffIDs: diffIDs, os: "linux",
        architecture: goField(config, "architecture").string, variant: goField(config, "variant").string)
}

/// Stable bytes, so equal images get equal manifest digests.
private func canonicalJSON(_ value: JSON) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
}

/// A reference from `RepoTags`: Moby needs a name that carries a tag.
private func legacyTagReference(_ tag: String) throws -> String {
    let tagged = tag.lastIndex(of: ":").map { !tag[$0...].contains("/") } ?? false
    guard tagged, !tag.contains("@") else { throw invalid("invalid tag \"\(tag.prefix(120))\"") }
    // Grammar, lowercase repository and 64-hex checks, shared with import.
    guard let reference = try importReference(repo: tag, tag: "") else { throw invalid("invalid tag \"\"") }
    return reference
}

/// One image for one native load. Apple's `ImageStore.load` runs every
/// descriptor of an index into a single ingest directory and copies a blob that
/// is already in the content store into it, so a second descriptor that names
/// the same stored blob fails with "item with the same name already exists"
/// (containerization 0.54.0, `ImageStore+OCILayout.swift` lines 80-89 and
/// `ImageStore+Import.swift` lines 185-196). Each image therefore gets its own
/// layout with exactly one descriptor, and its other names are applied by tag.
struct LegacyNativeLoad: Sendable {
    /// A layout directory whose blobs are hard links to the shared ones.
    let layout: String
    /// Normalized names; the first is the index descriptor's name.
    let names: [String]
}

/// What a classic archive converts to: the lines `docker load` reports, and one
/// native load per distinct image.
struct LegacyLoadPlan: Sendable {
    let images: [LegacyLoadedImage]
    let loads: [LegacyNativeLoad]

    /// Loads the images one at a time, then applies the remaining names with the
    /// runtime's tag operation, and returns the native reference of each image.
    /// On any failure it removes the names this request created; a tag it
    /// replaced in the store cannot be restored.
    func load(workspace: ArchiveWorkspace, runtime: any ContainerRuntime) async throws -> [String] {
        var created: [String] = []
        var loaded: [String] = []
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
                loaded.append(references[0])
                for name in item.names.dropFirst() {
                    try await runtime.tag(references[0], target: name)
                    created.append(name)
                }
            }
        } catch {
            for name in created.reversed() { try? await runtime.deleteImage(name) }
            throw error
        }
        return loaded
    }
}

/// Converts an extracted classic archive into one OCI layout per distinct image
/// for the native loader. Every layer is decoded to a plain tar (gzip, bzip2 and xz as
/// `docker load` accepts; zstd is `501`), walked like an import, and hashed:
/// its sha256 must be the `rootfs.diff_ids` entry the config gives it. The
/// config bytes become the config blob unchanged. Nothing here touches the
/// uploaded archive again: layers are moved out of `contents`, so conversion
/// adds no second copy of a plain layer, and a compressed one briefly keeps both.
func convertLegacyImageArchive(
    contents: String, symlinks: [String: String], workspace: ArchiveWorkspace, normalize: (String) throws -> String
) async throws -> LegacyLoadPlan {
    let files = LegacyArchiveFiles(directory: contents, symlinks: symlinks)
    let staging = try stageImageLayout(in: workspace)
    let blobs = staging.blobs
    let manifestPath = try files.resolve("manifest.json", "manifest.json")
    let entries = try legacyManifestEntries(try files.read(manifestPath, "manifest.json"))

    struct Converted {
        let manifest: (digest: String, size: Int64)
        let platform: JSON
        let names: [String]
        let image: LegacyLoadedImage
        /// Config, manifest and layer blobs of this image.
        let blobs: [String]
    }
    var configs: [String: LegacyConfig] = [:]
    var layers: [String: (digest: String, size: Int64)] = [:]
    var moved: Set<String> = []
    var storedLayers: Set<String> = []
    var layerBytes = 0
    var converted: [Converted] = []
    for entry in entries {
        try Task.checkCancellation()
        let configPath = try files.resolve(entry.config, "config", consumed: moved)
        let config: LegacyConfig
        if let known = configs[configPath] {
            config = known
        } else {
            config = try legacyConfig(
                try files.read(configPath, "image config"), name: entry.config, blobs: blobs)
            configs[configPath] = config
        }
        guard entry.layers.count == config.diffIDs.count else {
            throw invalid(
                "invalid manifest, layers length mismatch: expected \(entry.layers.count), got \(config.diffIDs.count)"
            )
        }
        var descriptors: [JSON] = []
        for (index, name) in entry.layers.enumerated() {
            let source = try files.resolve(name, "layer", consumed: moved)
            let blob: (digest: String, size: Int64)
            if let known = layers[source] {
                blob = known
            } else {
                // Moved, not copied: a duplicate reaches this file through its symlink.
                let input = workspace.directory + "/layer-\(layers.count).input"
                let output = workspace.directory + "/layer-\(layers.count).tar"
                try FileManager.default.moveItem(atPath: contents + "/" + source, toPath: input)
                do {
                    try await stageRootfsLayer(input, to: output, limit: maxBuildBytes - layerBytes)
                    try? FileManager.default.removeItem(atPath: input)
                    blob = try await Task.detached { try moveIntoBlobs(output, blobs: blobs) }.value
                } catch let error as APIError {
                    throw APIError(error.status, "layer \(name.prefix(120)): \(error.message)")
                } catch is DeadlineExceeded {
                    throw APIError(504, "layer \(name.prefix(120)) decoding timed out")
                }
                layers[source] = blob
                moved.insert(source)
                if storedLayers.insert(blob.digest).inserted { layerBytes += Int(blob.size) }
            }
            guard blob.digest == config.diffIDs[index] else {
                throw invalid(
                    "invalid diffID for layer \(index): expected \"\(config.diffIDs[index])\", got \"\(blob.digest)\"")
            }
            descriptors.append([
                "mediaType": "application/vnd.oci.image.layer.v1.tar", "digest": .string(blob.digest),
                "size": .integer(blob.size),
            ])
        }
        var names: [String] = []
        var familiar: [String] = []
        for tag in entry.tags {
            let reference = try legacyTagReference(tag)
            names.append(try normalize(reference))
            familiar.append(familiarImageName(try canonicalImageReference(reference)))
        }
        let manifest = try writeBlob(
            try canonicalJSON([
                "schemaVersion": 2, "mediaType": "application/vnd.oci.image.manifest.v1+json",
                "config": [
                    "mediaType": "application/vnd.oci.image.config.v1+json", "digest": .string(config.blob.digest),
                    "size": .integer(config.blob.size),
                ],
                "layers": .array(descriptors),
            ]), blobs: blobs)
        var platform: JSON = ["os": .string(config.os)]
        if !config.architecture.isEmpty { platform["architecture"] = .string(config.architecture) }
        if !config.variant.isEmpty { platform["variant"] = .string(config.variant) }
        converted.append(
            Converted(
                manifest: manifest, platform: platform, names: names,
                image: LegacyLoadedImage(id: manifest.digest, tags: familiar),
                blobs: [config.blob.digest, manifest.digest] + descriptors.map { $0["digest"].string }))
    }

    // A name moves to the last image that lists it, as `AddTag` replaces a tag;
    // an image that loses all its names stays loaded under its digest. Entries
    // that converted to the same manifest are one image.
    var owners: [String: Int] = [:]
    for (position, image) in converted.enumerated() { for name in image.names { owners[name] = position } }
    var order: [String] = []
    var groups: [String: (image: Converted, names: [String])] = [:]
    for (position, image) in converted.enumerated() {
        let digest = image.manifest.digest
        if groups[digest] == nil {
            groups[digest] = (image, [])
            order.append(digest)
        }
        for name in image.names where owners[name] == position && !groups[digest]!.names.contains(name) {
            groups[digest]!.names.append(name)
        }
    }
    var loads: [LegacyNativeLoad] = []
    var references = 0
    for (number, digest) in order.enumerated() {
        let group = groups[digest]!
        let names = group.names.isEmpty ? [untaggedCommitRepository + "@" + digest] : group.names
        references += names.count
        guard references <= maxLegacyReferences else {
            throw invalid("manifest.json names more than \(maxLegacyReferences) references")
        }
        let layout = workspace.directory + "/image-\(number)"
        try FileManager.default.createDirectory(atPath: layout + "/blobs/sha256", withIntermediateDirectories: true)
        for blob in Set(group.image.blobs) {
            let name = String(blob.dropFirst(7))
            try FileManager.default.linkItem(atPath: blobs + "/" + name, toPath: layout + "/blobs/sha256/" + name)
        }
        let descriptor: JSON = [
            "mediaType": "application/vnd.oci.image.manifest.v1+json", "digest": .string(digest),
            "size": .integer(group.image.manifest.size),
            "annotations": [
                "org.opencontainers.image.ref.name": .string(names[0]),
                "io.containerd.image.name": .string(names[0]),
                "com.apple.containerization.image.name": .string(names[0]),
            ],
            "platform": group.image.platform,
        ]
        try JSON.object(["imageLayoutVersion": "1.0.0"]).data()
            .write(to: URL(fileURLWithPath: layout + "/oci-layout"))
        try canonicalJSON(["schemaVersion": 2, "manifests": [descriptor]])
            .write(to: URL(fileURLWithPath: layout + "/index.json"))
        loads.append(LegacyNativeLoad(layout: layout, names: names))
    }
    return LegacyLoadPlan(images: converted.map(\.image), loads: loads)
}
