import Darwin
import Foundation

extension Gateway {
    func loadImages(_ request: Request) async throws -> Response {
        for key in request.query.keys where key != "quiet" { throw unsupported("image load option \(key)") }
        let quiet = try archiveFlag(request, "quiet")
        let runtime = runtime
        let prepared = try await prepareImageLoad(
            request.body, parent: store.directory, normalize: { try runtime.normalizeImageReference($0) })
        let workspace = prepared.workspace
        let archive = prepared.archive
        let legacy = prepared.legacy
        let split = prepared.split
        return Response(contentType: "application/json") { output in
            // Also releases staging when the response is abandoned before streaming.
            defer { withExtendedLifetime(workspace) {} }
            do {
                try Task.checkCancellation()
                if !quiet { try await output.json(["stream": "Loading image archive with Apple Container\n"]) }
                if let legacy {
                    // One bounded deadline for the whole sequence of native loads and tags.
                    let loaded = try await withTimeout(.seconds(300)) {
                        try await loadOneImagePerCall(legacy.loads, workspace: workspace, runtime: runtime)
                    }
                    guard !loaded.isEmpty else { throw APIError(502, "native image loader returned no images") }
                    try await self.recordImageUpdates(Array(loaded.joined()))
                    // Reported only once every image is in the store.
                    for group in loaded { await self.emit("image", "load", group[0].reference) }
                    // Moby's `Load` names each tag, and lists IDs only when the last image has none.
                    for tag in legacy.images.flatMap(\.tags) {
                        try await output.json(["stream": .string("Loaded image: \(tag)\n")])
                    }
                    if legacy.images.last?.tags.isEmpty == true {
                        for image in legacy.images {
                            try await output.json(["stream": .string("Loaded image ID: \(image.id)\n")])
                        }
                    }
                    return
                }
                if let split {
                    let loaded = try await withTimeout(.seconds(300)) {
                        try await loadOneImagePerCall(split, workspace: workspace, runtime: runtime)
                    }
                    try await self.recordImageUpdates(Array(loaded.joined()))
                    // The names one native load of the whole index would have reported.
                    for reference in loaded.joined().map(\.reference) {
                        await self.emit("image", "load", reference)
                        try await output.json(["stream": .string("Loaded image: \(reference)\n")])
                    }
                    return
                }
                guard let archive else { throw APIError(500, "image archive was not staged") }
                let loaded = try await withTimeout(.seconds(300)) {
                    try await runtime.loadImageDescriptions(from: archive)
                }
                guard !loaded.isEmpty else { throw APIError(502, "native image loader returned no images") }
                try await self.recordImageUpdates(loaded)
                for reference in loaded.map(\.reference) {
                    await self.emit("image", "load", reference)
                    try await output.json(["stream": .string("Loaded image: \(reference)\n")])
                }
            } catch {
                try? await output.json([
                    "error": .string(String(describing: error)),
                    "errorDetail": ["message": .string(String(describing: error))],
                ])
            }
        }
    }
}

struct PreparedImageLoad: Sendable {
    let workspace: ArchiveWorkspace
    /// The OCI-layout tar for one native load; nil when `legacy` or `split` is set.
    let archive: String?
    /// Set for a classic Docker archive: one native load per image, and what
    /// Moby's `Load` reports for each.
    let legacy: LegacyLoadPlan?
    /// Set for an OCI layout whose index has several descriptors: one native
    /// load per distinct manifest (`splitImageLayout`).
    let split: [NativeImageLoad]?
}

/// Loads BuildKit's Docker-exporter tar and returns every name it stored. The
/// exporter writes one index descriptor per `--tag`, all naming the same
/// manifest (BuildKit v0.34.1 `exporter/oci/export.go` line 214, containerd
/// v2.4.1 `core/images/archive/exporter.go` lines 115-128), so a build with
/// several tags is split like a Docker 25 save.
func loadImageExport(_ body: Data, parent: String, runtime: any ContainerRuntime) async throws -> [LoadedImage] {
    let prepared = try await prepareImageLoad(body, parent: parent, normalize: nil)
    defer { withExtendedLifetime(prepared.workspace) {} }
    let references = try await withTimeout(.seconds(300)) {
        if let split = prepared.split {
            return try await loadOneImagePerCall(split, workspace: prepared.workspace, runtime: runtime)
                .flatMap { $0 }
        }
        guard let archive = prepared.archive else { throw APIError(500, "image archive was not staged") }
        return try await runtime.loadImageDescriptions(from: archive)
    }
    guard !references.isEmpty else { throw APIError(502, "native image loader returned no images") }
    return references
}

/// Stages an upload for the native loader. An OCI layout is validated and
/// repacked as it is. With `normalize`, an archive that has no OCI layout but a
/// classic `manifest.json` is converted into one first (`ImageLoadLegacy.swift`).
func prepareImageLoad(
    _ body: Data, parent: String, normalize: (@Sendable (String) throws -> String)?
) async throws -> PreparedImageLoad {
    guard body.count <= maxImageArchiveBytes else { throw APIError(413, "image archive exceeds 32 GiB") }
    let workspace = try ArchiveWorkspace(parent: parent)
    let contents = workspace.directory + "/contents"
    try privateDirectory(contents)
    let acceptLegacy = normalize != nil
    // The symlinks of a classic archive, or nil for an OCI layout.
    let preparation = Task.detached { () throws -> [String: String]? in
        let extraction = try extractBuild(
            body, to: contents, limit: maxImageArchiveBytes, recordSymlinks: acceptLegacy)
        if acceptLegacy, try isLegacyImageArchive(contents) { return extraction.symlinks }
        // Links stay unsupported in OCI layouts, as in every other extraction.
        guard extraction.symlinks.isEmpty else { throw unsupported("archive links and special files (entry type 50)") }
        try validateImageLayout(contents)
        return nil
    }
    let symlinks = try await withTaskCancellationHandler {
        try await preparation.value
    } onCancel: {
        preparation.cancel()
    }
    try Task.checkCancellation()
    if let symlinks, let normalize {
        let plan = try await convertLegacyImageArchive(
            contents: contents, symlinks: symlinks, workspace: workspace, normalize: normalize)
        try Task.checkCancellation()
        return PreparedImageLoad(workspace: workspace, archive: nil, legacy: plan, split: nil)
    }
    if let loads = try splitImageLayout(contents, workspace: workspace) {
        return PreparedImageLoad(workspace: workspace, archive: nil, legacy: nil, split: loads)
    }
    let archive = workspace.directory + "/image.tar"
    // Only validated ordinary files reach Apple's archive reader. Drop unknown
    // PAX fields, host metadata and alternate outer-tar interpretations.
    _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(
        [
            "--format=pax", "--no-xattrs", "--no-acls", "--no-fflags", "--no-mac-metadata",
            "-cf", archive, "-C", contents, ".",
        ], timeout: .seconds(300))
    try checkPackedSize(archive)
    return PreparedImageLoad(workspace: workspace, archive: archive, legacy: nil, split: nil)
}

func checkPackedSize(_ archive: String) throws {
    let size = try FileManager.default.attributesOfItem(atPath: archive)[.size] as? NSNumber
    guard let size, size.intValue <= maxImageArchiveBytes else { throw APIError(413, "image archive exceeds 32 GiB") }
}

/// Native loading accepts OCI layouts, including BuildKit's Docker-export tar.
/// Image layer blobs stay opaque here; native content ingestion checks their
/// descriptors/digests and unpacks filesystem layers when a container is created.
func validateImageLayout(_ directory: String) throws {
    func control(_ name: String) throws -> JSON {
        var info = stat()
        guard lstat(directory + "/" + name, &info) == 0 else {
            throw unsupported("image archive must contain an OCI layout (oci-layout and index.json)")
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= 1 << 20 else {
            throw invalid("image layout control file \(name) must be a regular file of at most 1 MiB")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: directory + "/" + name))
        do { return try JSON.decode(data) } catch {
            throw invalid("image layout control file \(name) is not valid JSON")
        }
    }
    guard try control("oci-layout")["imageLayoutVersion"].string == "1.0.0" else {
        throw unsupported("OCI image layout version")
    }
    let index = try control("index.json")
    guard index["schemaVersion"].int == 2, case .array(let manifests) = index["manifests"],
        !manifests.isEmpty
    else { throw invalid("image layout index must contain schemaVersion 2 and at least one manifest") }
}

/// Splits an OCI layout for `loadOneImagePerCall`; nil when its index has a single
/// descriptor. Docker 25 and later write one descriptor per tag, all naming the
/// same manifest (Moby v26.1.0 `image/tarexport/save.go`), and images saved
/// together usually share a stored base layer, so one native load of such an
/// index fails (see `NativeImageLoad`). Each distinct manifest keeps its first
/// descriptor unchanged in a layout of its own, with hard links to the blobs it
/// reaches. Additional names are installed against the native import receipt.
func splitImageLayout(_ contents: String, workspace: ArchiveWorkspace) throws -> [NativeImageLoad]? {
    let index = try JSON.decode(Data(contentsOf: URL(fileURLWithPath: contents + "/index.json")))
    let descriptors = index["manifests"].array
    guard descriptors.count > 1 else { return nil }
    guard descriptors.count <= maxLegacyReferences else {
        throw invalid("image layout index names more than \(maxLegacyReferences) images")
    }
    var order: [String] = []
    var groups: [String: (descriptor: JSON, names: [String])] = [:]
    for descriptor in descriptors {
        let digest = try layoutBlobName(descriptor)
        let name = nativeLayoutName(descriptor)
        guard groups[digest] != nil else {
            groups[digest] = (descriptor, [name])
            order.append(digest)
            continue
        }
        // A descriptor without a name only repeats the image under its digest.
        if !name.hasPrefix("untagged@"), !groups[digest]!.names.contains(name) { groups[digest]!.names.append(name) }
    }
    let blobs = contents + "/blobs/sha256"
    var loads: [NativeImageLoad] = []
    for (number, digest) in order.enumerated() {
        let group = groups[digest]!
        let layout = workspace.directory + "/image-\(number)"
        try FileManager.default.createDirectory(atPath: layout + "/blobs/sha256", withIntermediateDirectories: true)
        for blob in try reachableLayoutBlobs(group.descriptor, blobs: blobs) {
            try FileManager.default.linkItem(atPath: blobs + "/" + blob, toPath: layout + "/blobs/sha256/" + blob)
        }
        try JSON.object(["imageLayoutVersion": "1.0.0"]).data()
            .write(to: URL(fileURLWithPath: layout + "/oci-layout"))
        try JSON.object(["schemaVersion": 2, "manifests": [group.descriptor]]).data()
            .write(to: URL(fileURLWithPath: layout + "/index.json"))
        loads.append(NativeImageLoad(layout: layout, names: group.names))
    }
    return loads
}

/// The reference Apple's loader gives a descriptor
/// (`LocalOCILayoutClient.getImageReferencefromDescriptor`, containerization 0.54.0).
func nativeLayoutName(_ descriptor: JSON) -> String {
    let annotations = descriptor["annotations"]
    for key in [
        "com.apple.containerization.image.name", "io.containerd.image.name", "org.opencontainers.image.ref.name",
    ] {
        if case .string(let name) = annotations[key] { return name }
    }
    return "untagged@" + descriptor["digest"].string
}

/// The hex file name of a descriptor's sha256 blob.
private func layoutBlobName(_ descriptor: JSON) throws -> String {
    let digest = descriptor["digest"].string
    let hex = digest.dropFirst(7)
    guard digest.hasPrefix("sha256:"), hex.utf8.count == 64,
        hex.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { throw invalid("image layout descriptor has an invalid digest \"\(digest.prefix(80))\"") }
    return String(hex)
}

/// Blobs a descriptor reaches through image indexes and manifests. Absent blobs
/// are skipped: a saved layout may omit platforms, which Apple's loader skips
/// too, and it reports any blob it does need.
private func reachableLayoutBlobs(_ root: JSON, blobs: String) throws -> Set<String> {
    let parents: Set<String> = [
        "application/vnd.oci.image.index.v1+json", "application/vnd.oci.image.manifest.v1+json",
        "application/vnd.docker.distribution.manifest.list.v2+json",
        "application/vnd.docker.distribution.manifest.v2+json",
    ]
    var found: Set<String> = []
    var pending = [root]
    while let descriptor = pending.popLast() {
        let blob = try layoutBlobName(descriptor)
        var info = stat()
        guard !found.contains(blob), lstat(blobs + "/" + blob, &info) == 0 else { continue }
        found.insert(blob)
        guard parents.contains(descriptor["mediaType"].string) else { continue }
        guard info.st_size <= 4 << 20 else { throw invalid("image manifest \(blob.prefix(12)) exceeds 4 MiB") }
        guard let content = try? JSON.decode(Data(contentsOf: URL(fileURLWithPath: blobs + "/" + blob))) else {
            continue
        }
        pending += content["manifests"].array + content["layers"].array
        if content["config"] != .null { pending.append(content["config"]) }
    }
    return found
}
