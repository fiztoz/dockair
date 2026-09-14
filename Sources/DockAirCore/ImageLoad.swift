import Darwin
import Foundation

extension Gateway {
    func loadImages(_ request: Request) async throws -> Response {
        for key in request.query.keys where key != "quiet" { throw unsupported("image load option \(key)") }
        let quiet = try archiveFlag(request, "quiet")
        let (workspace, archive) = try await prepareImageArchive(request.body, parent: store.directory)
        let runtime = runtime
        return Response(contentType: "application/json") { output in
            // Also releases staging when the response is abandoned before streaming.
            defer { withExtendedLifetime(workspace) {} }
            do {
                try Task.checkCancellation()
                if !quiet { try await output.json(["stream": "Loading image archive with Apple Container\n"]) }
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

func prepareImageArchive(_ body: Data, parent: String) async throws -> (ArchiveWorkspace, String) {
    guard body.count <= maxBuildBytes else { throw APIError(413, "image archive exceeds 512 MiB") }
    let workspace = try ArchiveWorkspace(parent: parent)
    let contents = workspace.directory + "/contents"
    try privateDirectory(contents)
    let preparation = Task.detached {
        try extractBuild(body, to: contents)
        try validateImageLayout(contents)
    }
    try await withTaskCancellationHandler {
        try await preparation.value
    } onCancel: {
        preparation.cancel()
    }
    try Task.checkCancellation()
    let archive = workspace.directory + "/image.tar"
    // Only validated ordinary files reach Apple's archive reader. Drop unknown
    // PAX fields, host metadata and alternate outer-tar interpretations.
    _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(
        [
            "--format=pax", "--no-xattrs", "--no-acls", "--no-fflags", "--no-mac-metadata",
            "-cf", archive, "-C", contents, ".",
        ], timeout: .seconds(300))
    let size = try FileManager.default.attributesOfItem(atPath: archive)[.size] as? NSNumber
    guard let size, size.intValue <= maxBuildBytes else { throw APIError(413, "image archive exceeds 512 MiB") }
    return (workspace, archive)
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
