import Foundation

extension Gateway {
    /// `docker export`: Apple flattens the ext4 root filesystem into a tar,
    /// snapshotting the disk first when the container is running. The archive
    /// is staged privately so native failures surface before the 200 response.
    func exportContainer(_ request: Request, ref: String) async throws -> Response {
        let (record, native) = try await lookup(ref)
        guard let native else { throw missing("native container", ref) }
        guard native["configuration"]["labels"]["io.dockair.id"].string == record.id else {
            throw conflict("export container ownership changed")
        }
        guard ["running", "stopped"].contains(native["status"]["state"].string) else {
            throw conflict("export requires a running or stopped container")
        }
        let workspace = try ArchiveWorkspace(parent: store.directory)
        let archive = workspace.directory + "/rootfs.tar"
        try await runtime.export(record.runtimeName, to: archive)
        let reader = try FileHandle(forReadingFrom: URL(fileURLWithPath: archive))
        emit("container", "export", record.id, labels: ["name": .string(record.name)])
        return Response(contentType: "application/x-tar") { output in
            // Capturing both owners also covers responses whose stream never starts.
            defer {
                withExtendedLifetime(workspace) {}
                try? reader.close()
            }
            try await pump(reader) { try await output.write($0) }
        }
    }
}
