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
        try await exportRootfs(record, to: archive, running: native["status"]["state"].string == "running")
        let reader = try FileHandle(forReadingFrom: URL(fileURLWithPath: archive))
        let id = record.id
        let attributes = record.eventAttributes
        return Response(contentType: "application/x-tar") { output in
            // Capturing both owners also covers responses whose stream never starts.
            defer {
                withExtendedLifetime(workspace) {}
                try? reader.close()
            }
            try await pump(reader) { try await output.write($0) }
            await self.emit("container", "export", id, labels: attributes)
        }
    }

    /// Apple picks the running (disk snapshot) or stopped export path from its
    /// own state, which can still say running after the guest has exited. When
    /// the running path fails, wait up to five seconds for the stop to be
    /// recorded and retry once through the stopped path.
    func exportRootfs(_ record: ContainerRecord, to archive: String, running: Bool) async throws {
        do { return try await runtime.export(record.runtimeName, to: archive) } catch {
            guard running else { throw error }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while ContinuousClock.now < deadline {
                let native = try? await runtime.container(record.runtimeName)
                guard native?["configuration"]["labels"]["io.dockair.id"].string == record.id else { throw error }
                if native?["status"]["state"].string == "stopped" { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard (try? await runtime.container(record.runtimeName))?["status"]["state"].string == "stopped" else {
                throw error
            }
            try? FileManager.default.removeItem(atPath: archive)
            try await runtime.export(record.runtimeName, to: archive)
        }
    }
}
