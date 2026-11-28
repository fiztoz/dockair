import ContainerAPIClient
import ContainerResource
import ContainerRuntimeClient
import Darwin
import Foundation
import SystemPackage

/// A disk version is checked again after helper shutdown, before publication.
/// Keeping the original descriptor open also prevents inode reuse defeating it.
struct ArchiveDiskIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanoseconds = info.st_ctimespec.tv_nsec
    }
}

/// APFS clones preserve every untouched inode and extended attribute without
/// unpacking an entire image on macOS or mounting a live target disk twice.
final class ArchiveDiskClone: Sendable {
    let original: String
    let cloned: String
    private let descriptor: Int32
    private let identity: ArchiveDiskIdentity

    init(original: String, cloned: String, operation: String = "stopped-container archives") throws {
        self.original = original
        self.cloned = cloned
        let fd = open(original, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                info.st_uid == getuid(), info.st_nlink == 1
            else { throw conflict("archive root filesystem must be an owned regular file with one link") }
            guard fclonefileat(fd, AT_FDCWD, cloned, 0) == 0 else {
                throw unsupported("\(operation) without same-volume APFS cloning")
            }
            self.identity = ArchiveDiskIdentity(info)
            self.descriptor = fd
        } catch {
            close(fd)
            throw error
        }
    }
    deinit { close(descriptor) }

    func verify() throws {
        var path = stat()
        var held = stat()
        guard lstat(original, &path) == 0, fstat(descriptor, &held) == 0,
            path.st_mode & S_IFMT == S_IFREG, path.st_nlink == 1, path.st_uid == getuid(),
            ArchiveDiskIdentity(path) == identity, ArchiveDiskIdentity(held) == identity
        else { throw conflict("container root filesystem changed during archive transfer") }
    }

    func publish() throws {
        try verify()
        let fd = open(cloned, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
            info.st_uid == getuid(), fsync(fd) == 0
        else { throw conflict("archive clone is not a valid owned disk") }
        try verify()
        guard rename(cloned, original) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

/// A newly created container has only a runtime configuration. Build its first
/// bundle off to the side, then exchange directories after the helper unmounts.
/// Publishing individual files would let a failed upload leave a partial bundle.
final class ArchiveInitialBundle: Sendable {
    let path: URL
    let configuration: RuntimeConfiguration
    private let data: Data
    private let descriptor: Int32
    private let identity: ArchiveDiskIdentity
    private let configDescriptor: Int32
    private let configIdentity: ArchiveDiskIdentity
    private var configPath: String { path.appendingPathComponent("runtime-configuration.json").path }

    init(path: URL) throws {
        self.path = path
        let fd = open(path.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw conflict("initial archive bundle is not an owned directory") }
        let configFD = openat(fd, "runtime-configuration.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        do {
            var directoryInfo = stat()
            var configInfo = stat()
            guard fstat(fd, &directoryInfo) == 0, directoryInfo.st_uid == getuid(),
                configFD >= 0, fstat(configFD, &configInfo) == 0,
                configInfo.st_mode & S_IFMT == S_IFREG, configInfo.st_uid == getuid(),
                configInfo.st_nlink == 1, configInfo.st_size > 0, configInfo.st_size <= 1_048_576,
                try FileManager.default.contentsOfDirectory(atPath: path.path) == ["runtime-configuration.json"]
            else { throw conflict("initial archive bundle contains unexpected or changed files") }
            var data = Data(count: Int(configInfo.st_size))
            let readCount = data.withUnsafeMutableBytes { pread(configFD, $0.baseAddress, $0.count, 0) }
            guard readCount == data.count else { throw conflict("cannot read initial archive configuration") }
            let configuration = try JSONDecoder().decode(RuntimeConfiguration.self, from: data)
            guard configuration.path.standardizedFileURL.path == path.standardizedFileURL.path else {
                throw conflict("initial archive bundle path changed")
            }
            guard configuration.options?.rootFsOverride == nil,
                case .block(format: "ext4", cache: _, sync: _) = configuration.initialFilesystem.type,
                let rootfs = configuration.containerRootFilesystem,
                case .block(format: "ext4", cache: _, sync: _) = rootfs.type
            else { throw unsupported("initial archives for customized native filesystems") }
            self.configuration = configuration
            self.data = data
            self.descriptor = fd
            self.configDescriptor = configFD
            self.identity = ArchiveDiskIdentity(directoryInfo)
            self.configIdentity = ArchiveDiskIdentity(configInfo)
        } catch {
            close(fd)
            if configFD >= 0 { close(configFD) }
            throw error
        }
    }

    deinit {
        close(descriptor)
        close(configDescriptor)
    }

    func verify() throws {
        var directoryInfo = stat()
        var heldDirectory = stat()
        var configInfo = stat()
        var heldConfig = stat()
        guard lstat(path.path, &directoryInfo) == 0, fstat(descriptor, &heldDirectory) == 0,
            lstat(configPath, &configInfo) == 0, fstat(configDescriptor, &heldConfig) == 0,
            ArchiveDiskIdentity(directoryInfo) == identity, ArchiveDiskIdentity(heldDirectory) == identity,
            ArchiveDiskIdentity(configInfo) == configIdentity, ArchiveDiskIdentity(heldConfig) == configIdentity,
            try FileManager.default.contentsOfDirectory(atPath: path.path) == ["runtime-configuration.json"]
        else { throw conflict("initial container bundle changed during archive transfer") }
    }

    func stage(
        disk: ArchiveDiskClone, directory: String, preservingBootFilesFrom bootBundle: ContainerResource.Bundle? = nil
    )
        throws -> URL
    {
        try verify()
        let stagedPath = URL(fileURLWithPath: directory).appendingPathComponent("bundle")
        try privateDirectory(stagedPath.path)
        var rootfs = configuration.containerRootFilesystem!
        rootfs.source = disk.cloned
        let staged = try ContainerResource.Bundle.create(
            path: stagedPath, initialFilesystem: bootBundle?.initialFilesystem ?? configuration.initialFilesystem,
            kernel: bootBundle?.kernel ?? configuration.kernel,
            containerConfiguration: configuration.containerConfiguration, containerRootFilesystem: rootfs,
            options: configuration.options)
        // Bundle.create embeds absolute paths. Point them at the final location
        // before the atomic exchange, and preserve the original runtime config.
        var kernel = try staged.kernel
        kernel.path = path.appendingPathComponent("kernel.bin")
        try staged.write(filename: "kernel.json", value: kernel)
        var finalRootfs = try staged.containerRootfs
        finalRootfs.source = path.appendingPathComponent("rootfs.ext4").path
        try staged.setContainerRootFs(fs: finalRootfs)
        try data.write(to: stagedPath.appendingPathComponent("runtime-configuration.json"))
        return stagedPath
    }

    func publish(_ staged: URL) throws {
        try verify()
        guard renameatx_np(AT_FDCWD, staged.path, AT_FDCWD, path.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

func stoppedArchiveBlockedPaths(_ record: ContainerRecord) -> [String] {
    record.mounts.map(\.destination) + tmpfsTargets(record.config)
        + ["/proc", "/sys", "/dev", "/etc/hosts", "/etc/resolv.conf", "/etc/hostname"]
}

/// HEAD only examines a path. Recursive reads and uploaded entries must also
/// refuse ancestors of mounts, rather than exposing hidden backing directories.
func validateStoppedArchivePath(_ path: String, record: ContainerRecord, recursive: Bool) throws {
    let path = FilePath(path).lexicallyNormalized().string
    for raw in stoppedArchiveBlockedPaths(record) {
        let blocked = FilePath(raw).lexicallyNormalized().string
        if path == blocked || path.hasPrefix(blocked + "/")
            || (recursive && (path == "/" || blocked.hasPrefix(path + "/")))
        {
            throw unsupported("stopped-container archive access overlapping mounted or generated path \(blocked)")
        }
    }
}

extension NativeRuntime {
    public func stoppedArchive(_ record: ContainerRecord, directory: String, writable: Bool) async throws
        -> any RuntimeArchiveSession
    {
        let before = try await container(record.runtimeName)
        try verifyStoppedArchiveOwner(record, native: before)
        let health = try await ClientHealthCheck.ping(timeout: .seconds(10))
        let bundleURL = health.appRoot.appendingPathComponent("containers").appendingPathComponent(record.runtimeName)
        // The public Bundle accessor describes the pinned 1.7.x on-disk layout.
        // Refuse replaced directories or customized rootfs paths before host IO.
        guard bundleURL.resolvingSymlinksInPath().path == bundleURL.standardizedFileURL.path else {
            throw conflict("native container bundle contains a symlink")
        }
        let bundle = ContainerResource.Bundle(path: bundleURL)
        let initial: ArchiveInitialBundle?
        let configuration: ContainerConfiguration
        let filesystem: Filesystem
        if FileManager.default.fileExists(atPath: bundle.filePath(for: "config.json").path) {
            initial = nil
            configuration = try bundle.configuration
            filesystem = try bundle.containerRootfs
            guard filesystem.isBlock, filesystem.source == bundle.containerRootfsBlock.path else {
                throw conflict("native archive root filesystem changed")
            }
        } else {
            guard record.runID == nil, before["status"]["startedDate"].optionalString == nil else {
                throw conflict("previously started container is missing its filesystem bundle")
            }
            let created = try ArchiveInitialBundle(path: bundleURL)
            guard let config = created.configuration.containerConfiguration,
                let rootfs = created.configuration.containerRootFilesystem
            else { throw conflict("initial archive configuration is incomplete") }
            initial = created
            configuration = config
            filesystem = rootfs
        }
        guard configuration.id == record.runtimeName, configuration.labels["io.dockair.id"] == record.id else {
            throw conflict("native archive bundle ownership changed")
        }
        if writable && configuration.readOnly {
            throw conflict("archive destination has a read-only root filesystem")
        }
        let workspace = try ArchiveWorkspace(parent: directory)
        let disk = try ArchiveDiskClone(original: filesystem.source, cloned: workspace.directory + "/rootfs.ext4")
        let helper = "dockair-archive-" + newID().prefix(16)
        let helperID = newID()
        let helperRecord = ContainerRecord(
            id: helperID, name: String(helper), runtimeName: String(helper), created: nowString(),
            config: [
                "Image": "alpine:3.22", "Cmd": ["sleep", "300"],
                "Labels": ["io.dockair.archive.parent": .string(record.id)],
                "HostConfig": ["Memory": 268_435_456, "NanoCpus": 1_000_000_000, "ReadonlyRootfs": true],
            ], platform: "linux/arm64", mounts: [])
        let session = NativeArchiveSession(
            runtime: self, record: record, before: before, helper: helperRecord,
            workspace: workspace, disk: disk, initial: initial)
        do {
            try await create(
                helperRecord, network: "none",
                archiveFilesystem: .block(
                    format: "ext4", source: disk.cloned, destination: session.root,
                    options: ["nodev", "nosuid", "noexec"] + (writable ? [] : ["ro"])))
            _ = try await start(helperRecord.runtimeName)
            try Task.checkCancellation()
            try await session.verifyTarget()
            return session
        } catch {
            let original = error
            do { try await Task.detached { try await session.close() }.value } catch {
                throw APIError(500, "Archive preparation failed: \(original); helper cleanup failed: \(error)")
            }
            throw original
        }
    }
}

func verifyStoppedArchiveOwner(_ record: ContainerRecord, native: JSON) throws {
    guard native["configuration"]["labels"]["io.dockair.id"].string == record.id else {
        throw conflict("stopped archive container ownership changed")
    }
    guard native["status"]["state"].string == "stopped", !record.restartPending else {
        throw conflict("archive access requires a stopped container without a pending restart")
    }
}

private final class NativeArchiveSession: RuntimeArchiveSession {
    let runtime: NativeRuntime
    let record: ContainerRecord
    let before: JSON
    let helper: ContainerRecord
    let workspace: ArchiveWorkspace
    let disk: ArchiveDiskClone
    let initial: ArchiveInitialBundle?
    var containerName: String { helper.runtimeName }
    let root = "/dockair-target"

    init(
        runtime: NativeRuntime, record: ContainerRecord, before: JSON, helper: ContainerRecord,
        workspace: ArchiveWorkspace, disk: ArchiveDiskClone, initial: ArchiveInitialBundle?
    ) {
        self.runtime = runtime
        self.record = record
        self.before = before
        self.helper = helper
        self.workspace = workspace
        self.disk = disk
        self.initial = initial
    }

    func verifyTarget() async throws {
        let current = try await runtime.container(record.runtimeName)
        try verifyStoppedArchiveOwner(record, native: current)
        guard current["status"]["startedDate"] == before["status"]["startedDate"],
            current["configuration"] == before["configuration"]
        else { throw conflict("native container changed during archive transfer") }
        try disk.verify()
        try initial?.verify()
    }

    func close() async throws {
        try await withTimeout(.seconds(30)) {
            do {
                let native = try await self.runtime.container(self.containerName)
                guard native["configuration"]["labels"]["io.dockair.id"].string == self.helper.id else {
                    throw conflict("archive helper ownership changed: \(self.containerName)")
                }
                try await self.runtime.delete(self.containerName, force: true)
            } catch {
                if runtimeError(error).status != 404 { throw error }
            }
        }
    }

    func commit() async throws {
        let staged = try initial?.stage(disk: disk, directory: workspace.directory)
        try await verifyTarget()
        try Task.checkCancellation()
        if let initial, let staged { try initial.publish(staged) } else { try disk.publish() }
    }
}

extension NativeRuntime {
    /// A created container's root filesystem image: its bundle's after the first start, and the
    /// initial bundle's (the image's snapshot) before it. Only read, while the container is not running.
    public func rootFilesystem(_ record: ContainerRecord) async throws -> String? {
        let health = try await ClientHealthCheck.ping(timeout: .seconds(10))
        let bundleURL = health.appRoot.appendingPathComponent("containers").appendingPathComponent(record.runtimeName)
        guard bundleURL.resolvingSymlinksInPath().path == bundleURL.standardizedFileURL.path else {
            throw conflict("native container bundle contains a symlink")
        }
        let bundle = ContainerResource.Bundle(path: bundleURL)
        let configuration: ContainerConfiguration
        let filesystem: Filesystem
        if FileManager.default.fileExists(atPath: bundle.filePath(for: "config.json").path) {
            configuration = try bundle.configuration
            filesystem = try bundle.containerRootfs
        } else {
            let created = try ArchiveInitialBundle(path: bundleURL)
            guard let config = created.configuration.containerConfiguration,
                let rootfs = created.configuration.containerRootFilesystem
            else { throw conflict("initial container configuration is incomplete") }
            configuration = config
            filesystem = rootfs
        }
        guard configuration.labels["io.dockair.id"] == record.id else {
            throw conflict("native container bundle ownership changed")
        }
        return filesystem.isBlock ? filesystem.source : nil
    }
}
