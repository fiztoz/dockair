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
        return Response(contentType: "application/json") { output in
            // Also releases staging when the response is abandoned before streaming.
            defer { withExtendedLifetime(workspace) {} }
            do {
                try Task.checkCancellation()
                if !quiet { try await output.json(["stream": "Loading image archive with Apple Container\n"]) }
                if let legacy {
                    // One bounded deadline for the whole sequence of native loads and tags.
                    let references = try await withTimeout(.seconds(300)) {
                        try await legacy.load(workspace: workspace, runtime: runtime)
                    }
                    guard !references.isEmpty else { throw APIError(502, "native image loader returned no images") }
                    // Reported only once every image is in the store.
                    for reference in references { await self.emit("image", "load", reference) }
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
                guard let archive else { throw APIError(500, "image archive was not staged") }
                let references = try await withTimeout(.seconds(300)) { try await runtime.loadImages(from: archive) }
                guard !references.isEmpty else { throw APIError(502, "native image loader returned no images") }
                for reference in references {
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
    /// The OCI-layout tar for the native loader; nil for a classic archive.
    let archive: String?
    /// Set for a classic Docker archive: one native load per image, and what
    /// Moby's `Load` reports for each.
    let legacy: LegacyLoadPlan?
}

func prepareImageArchive(_ body: Data, parent: String) async throws -> (ArchiveWorkspace, String) {
    let prepared = try await prepareImageLoad(body, parent: parent, normalize: nil)
    guard let archive = prepared.archive else { throw APIError(500, "image archive was not staged") }
    return (prepared.workspace, archive)
}

/// Stages an upload for the native loader. An OCI layout is validated and
/// repacked as it is. With `normalize`, an archive that has no OCI layout but a
/// classic `manifest.json` is converted into one first (`ImageLoadLegacy.swift`).
func prepareImageLoad(
    _ body: Data, parent: String, normalize: (@Sendable (String) throws -> String)?
) async throws -> PreparedImageLoad {
    guard body.count <= maxBuildBytes else { throw APIError(413, "image archive exceeds 512 MiB") }
    let workspace = try ArchiveWorkspace(parent: parent)
    let contents = workspace.directory + "/contents"
    try privateDirectory(contents)
    let acceptLegacy = normalize != nil
    // The symlinks of a classic archive, or nil for an OCI layout.
    let preparation = Task.detached { () throws -> [String: String]? in
        let extraction = try extractBuild(body, to: contents, recordSymlinks: acceptLegacy)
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
        return PreparedImageLoad(workspace: workspace, archive: nil, legacy: plan)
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
    return PreparedImageLoad(workspace: workspace, archive: archive, legacy: nil)
}

func checkPackedSize(_ archive: String) throws {
    let size = try FileManager.default.attributesOfItem(atPath: archive)[.size] as? NSNumber
    guard let size, size.intValue <= maxBuildBytes else { throw APIError(413, "image archive exceeds 512 MiB") }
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
