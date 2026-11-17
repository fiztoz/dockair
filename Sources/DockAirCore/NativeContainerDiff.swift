import ContainerAPIClient
import ContainerResource
import ContainerRuntimeClient
import ContainerizationError
import ContainerizationOCI
import Darwin
import Foundation
import Synchronization

private final class DiffWorkspace: Sendable {
    let directory: String
    private let retained = Mutex(false)
    init(parent: String) throws {
        directory = parent + "/diff-" + newID()
        try privateDirectory(directory)
    }
    func retainAfterCleanupFailure() { retained.withLock { $0 = true } }
    deinit {
        if !retained.withLock({ $0 }) { try? FileManager.default.removeItem(atPath: directory) }
    }
}

/// Hold the live inode across snapshot RPCs. Content may change while running; identity/size may not.
private final class DiffSourceFile: Sendable {
    let path: String
    private let descriptor: Int32
    private let identity: ArchiveDiskIdentity
    init(path: String, workspace: String) throws {
        self.path = path
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            var info = stat()
            var directory = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                info.st_uid == getuid(), info.st_nlink == 1
            else { throw conflict("diff requires an owned regular rootfs disk with one link") }
            guard stat(workspace, &directory) == 0, directory.st_dev == info.st_dev else {
                throw unsupported("filesystem diff without same-volume APFS snapshots")
            }
            identity = ArchiveDiskIdentity(info)
            descriptor = fd
        } catch {
            close(fd)
            throw error
        }
    }
    deinit { close(descriptor) }
    func verify() throws {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == getuid(), info.st_nlink == 1,
            info.st_dev == identity.device, info.st_ino == identity.inode, info.st_size == identity.size
        else { throw conflict("diff rootfs disk identity changed") }
    }
}

private struct DiffRoot {
    let configuration: ContainerConfiguration
    let filesystem: Filesystem
    let initial: ArchiveInitialBundle?
}

extension NativeRuntime {
    public func containerChanges(_ record: ContainerRecord, excluding: [String], directory: String) async throws
        -> [JSON]
    {
        try Task.checkCancellation()
        let before = try await container(record.runtimeName)
        try validateContainerDiffTarget(record, native: before)
        let root = try await diffRoot(record, before: before)
        let images = try await ClientImage.list()
        // Never resolve the user's mutable tag to infer the original image.
        guard let base = images.first(where: { $0.descriptor.digest == root.configuration.image.descriptor.digest })
        else {
            throw unsupported("filesystem diff without the original cached image descriptor")
        }
        guard let helperImage = images.first(where: { $0.reference == containerDiffHelperImage }) else {
            throw unsupported("filesystem diff without cached \(containerDiffHelperImage)")
        }
        let helperPlatform = Platform(arch: "arm64", os: "linux")
        let baseFilesystem = try await diffCachedSnapshot(base, platform: root.configuration.platform)
        _ = try await diffCachedSnapshot(helperImage, platform: helperPlatform)
        try await verifyDiffHelperPrerequisites()
        guard case .block(let format, _, _) = baseFilesystem.type, format == "ext4" else {
            throw unsupported("filesystem diff with a non-ext4 base image")
        }
        let workspace = try DiffWorkspace(parent: directory)
        let live = try DiffSourceFile(path: root.filesystem.source, workspace: workspace.directory)
        let baseClone = try ArchiveDiskClone(
            original: baseFilesystem.source, cloned: workspace.directory + "/base.ext4", operation: "filesystem diff")
        try validateDiffExt4Snapshot(baseClone.cloned, frozen: false)
        let currentPath = workspace.directory + "/current.ext4"
        let stoppedClone: ArchiveDiskClone?
        if before["status"]["state"].string == "running" {
            stoppedClone = nil
            let source = root.filesystem.source
            let name = record.runtimeName
            let handler = root.configuration.runtimeHandler
            try Task.checkCancellation()
            // Drain the freeze/copy/thaw RPC even if the HTTP client cancels. Never remove its
            // destination or disconnect a filesystem-freezing request while it is in flight.
            try await Task.detached {
                let client = try await RuntimeClient.create(id: name, runtime: handler)
                try await client.snapshotDisk(imagePath: source, destinationPath: currentPath)
            }.value
        } else {
            stoppedClone = try ArchiveDiskClone(
                original: root.filesystem.source, cloned: currentPath, operation: "filesystem diff")
        }
        let snapshot = try DiffSourceFile(path: currentPath, workspace: workspace.directory)
        try validateDiffExt4Snapshot(currentPath, frozen: before["status"]["state"].string == "running")
        try live.verify()
        try root.initial?.verify()
        try validateContainerDiffTarget(record, native: await container(record.runtimeName), before: before)
        try Task.checkCancellation()

        let helperID = newID()
        let helperName = "dockair-diff-" + helperID.prefix(16)
        var configuration = ContainerConfiguration(
            id: helperName, image: helperImage.description,
            process: ProcessConfiguration(
                executable: "/bin/sleep", arguments: ["300"], environment: ["PATH=/usr/local/bin:/usr/bin:/bin"]))
        configuration.platform = helperPlatform
        configuration.labels = ["io.dockair.id": helperID, "io.dockair.diff.parent": record.id]
        configuration.readOnly = true
        configuration.resources.cpus = 1
        configuration.resources.memoryInBytes = 512 * 1024 * 1024
        configuration.mounts = [
            .block(
                format: "ext4", source: baseClone.cloned, destination: "/dockair-diff-base",
                options: ["ro", "noload", "nodev", "nosuid", "noexec"]),
            .block(
                format: "ext4", source: currentPath, destination: "/dockair-diff-current",
                options: ["ro", "noload", "nodev", "nosuid", "noexec"]),
        ]
        // No networks, shares, sockets, inherited image commands, target executables or added capabilities.
        let prepared = configuration
        let result: Result<[JSON], any Error>
        do {
            // A cancelled create/start must settle before cleanup can decide whether the helper exists.
            try await Task.detached { try await self.createDiffHelper(prepared) }.value
            try Task.checkCancellation()
            let created = try await container(helperName)
            guard created["configuration"]["labels"]["io.dockair.id"].string == helperID,
                created["configuration"]["image"]["descriptor"]["digest"].string == helperImage.descriptor.digest
            else { throw conflict("diff helper image descriptor or ownership changed") }
            _ = try await Task.detached { try await self.start(helperName) }.value
            try Task.checkCancellation()
            result = .success(try await captureContainerDiff(self, helper: helperName, excluding: excluding))
        } catch { result = .failure(error) }
        do {
            try await Task.detached {
                try await withTimeout(.seconds(30)) {
                    do {
                        let native = try await self.container(helperName)
                        guard native["configuration"]["labels"]["io.dockair.id"].string == helperID,
                            native["configuration"]["labels"]["io.dockair.diff.parent"].string == record.id
                        else { throw conflict("diff helper ownership changed: \(helperName)") }
                        try await self.delete(helperName, force: true)
                    } catch {
                        if runtimeError(error).status != 404 { throw error }
                    }
                }
            }.value
        } catch {
            workspace.retainAfterCleanupFailure()
            throw APIError(
                500, "diff helper cleanup failed; private workspace retained at \(workspace.directory): \(error)")
        }
        let changes = try result.get()
        try Task.checkCancellation()
        try validateContainerDiffTarget(record, native: await container(record.runtimeName), before: before)
        try live.verify()
        try snapshot.verify()
        try baseClone.verify()
        try stoppedClone?.verify()
        try root.initial?.verify()
        return changes
    }

    private func diffRoot(_ record: ContainerRecord, before: JSON) async throws -> DiffRoot {
        let health = try await ClientHealthCheck.ping(timeout: .seconds(10))
        let path = health.appRoot.appendingPathComponent("containers").appendingPathComponent(record.runtimeName)
        guard path.resolvingSymlinksInPath().path == path.standardizedFileURL.path else {
            throw conflict("diff container bundle contains a symlink")
        }
        let bundle = ContainerResource.Bundle(path: path)
        let configuration: ContainerConfiguration
        let filesystem: Filesystem
        let initial: ArchiveInitialBundle?
        if FileManager.default.fileExists(atPath: bundle.filePath(for: "config.json").path) {
            initial = nil
            configuration = try bundle.configuration
            filesystem = try bundle.containerRootfs
            guard filesystem.source == bundle.containerRootfsBlock.path else {
                throw conflict("diff refuses a customized rootfs source")
            }
        } else {
            guard before["status"]["state"].string == "stopped", record.runID == nil,
                before["status"]["startedDate"].optionalString == nil
            else { throw conflict("diff initial container has already started") }
            let created = try ArchiveInitialBundle(path: path)
            guard let config = created.configuration.containerConfiguration,
                let rootfs = created.configuration.containerRootFilesystem
            else { throw conflict("diff initial container configuration is incomplete") }
            initial = created
            configuration = config
            filesystem = rootfs
        }
        guard configuration.id == record.runtimeName, configuration.labels["io.dockair.id"] == record.id,
            configuration.image.descriptor.digest == before["configuration"]["image"]["descriptor"]["digest"].string
        else { throw conflict("diff bundle ownership or original image descriptor changed") }
        guard configuration.runtimeHandler == "container-runtime-linux",
            case .block(let format, _, _) = filesystem.type, format == "ext4"
        else { throw unsupported("filesystem diff with a non-native or non-ext4 rootfs") }
        return DiffRoot(configuration: configuration, filesystem: filesystem, initial: initial)
    }
}

private func diffCachedSnapshot(_ image: ClientImage, platform: Platform) async throws -> Filesystem {
    do { return try await image.getSnapshot(platform: platform) } catch let error as ContainerizationError
        where error.isCode(.notFound)
    {
        throw unsupported("filesystem diff without a cached image snapshot for \(image.reference) on \(platform)")
    }
}
