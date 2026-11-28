import ContainerizationArchive
import ContainerizationEXT4
import Darwin
import Foundation
import SystemPackage

/// Moby copies the image's content at a volume's destination into the volume when a
/// container is created with it and the volume is empty (`populateVolumes`, then
/// `copyExistingContents` with continuity's `fs.CopyDir`, which also copies the top
/// directory's owner and mode). DockAir reads that content from the container's root
/// filesystem on the host, so no helper VM is needed.
struct ImageTreeEntry {
    enum Kind: Equatable {
        case directory
        case file
        case symlink(String)
        /// A further name for a file already listed at this relative path.
        case hardlink(String)
    }
    /// Relative to the copied directory; empty for that directory itself.
    let path: String
    let kind: Kind
    /// Permission bits, including setuid, setgid and sticky.
    let mode: UInt16
    let uid: UInt32
    let gid: UInt32
    let times: FileTimestamps
    /// Extended attributes, such as `security.capability` file capabilities and ACLs.
    var xattrs: [String: Data] = [:]
}

/// A subtree of an ext4 root filesystem, through Apple's public reader. Extended attributes
/// are parsed here: Apple's reader decodes them only for export, into types without public
/// fields. Sockets, FIFOs and devices are skipped.
final class ImageTree {
    let reader: EXT4.EXT4Reader
    private let device: FileHandle
    private let blockSize: UInt64

    init(rootfs: String) throws {
        reader = try EXT4.EXT4Reader(blockDevice: FilePath(rootfs))
        device = try FileHandle(forReadingFrom: URL(fileURLWithPath: rootfs))
        blockSize = UInt64(reader.superBlock.blockSize)
    }
    deinit { try? device.close() }

    /// Entries under `path`, the directory itself first and parents before children, or nil
    /// when the image has no directory there.
    func entries(at path: String) throws -> [ImageTreeEntry]? {
        guard let root = try? reader.stat(FilePath(path)), root.inode.mode & 0xF000 == 0x4000 else { return nil }
        var result = [try entry("", inode: root.inode, kind: .directory)]
        var firstNames: [EXT4.InodeNumber: String] = [:]
        var pending = [""]
        while let relative = pending.popLast() {
            for name in try reader.listDirectory(FilePath(join(path, relative))).sorted() {
                guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
                    throw APIError(502, "image directory entry has an invalid name: \(name)")
                }
                let child = relative.isEmpty ? name : relative + "/" + name
                let (number, inode) = try reader.stat(FilePath(join(path, child)), followSymlinks: false)
                switch inode.mode & 0xF000 {
                case 0x4000:
                    result.append(try entry(child, inode: inode, kind: .directory))
                    pending.append(child)
                case 0x8000:
                    if inode.linksCount > 1, let first = firstNames[number] {
                        result.append(try entry(child, inode: inode, kind: .hardlink(first)))
                    } else {
                        if inode.linksCount > 1 { firstNames[number] = child }
                        result.append(try entry(child, inode: inode, kind: .file))
                    }
                case 0xA000: result.append(try entry(child, inode: inode, kind: .symlink(try linkTarget(inode))))
                default: continue
                }
            }
        }
        return result
    }

    func contents(_ path: String) -> ImageFileStream { ImageFileStream(reader: reader, path: FilePath(path)) }

    func join(_ base: String, _ relative: String) -> String {
        relative.isEmpty ? base : (base.hasSuffix("/") ? base : base + "/") + relative
    }

    private func entry(_ path: String, inode: EXT4.Inode, kind: ImageTreeEntry.Kind) throws -> ImageTreeEntry {
        func date(_ seconds: UInt32, _ extra: UInt32) -> Date {
            // The low two extra bits extend the signed seconds; the rest are nanoseconds.
            let whole = Int64(Int32(bitPattern: seconds)) + (Int64(extra & 3) << 32)
            return Date(timeIntervalSince1970: Double(whole) + Double(extra >> 2) / 1e9)
        }
        return ImageTreeEntry(
            path: path, kind: kind, mode: inode.mode & 0o7777,
            uid: UInt32(inode.uidHigh) << 16 | UInt32(inode.uid),
            gid: UInt32(inode.gidHigh) << 16 | UInt32(inode.gid),
            times: FileTimestamps(
                access: date(inode.atime, inode.atimeExtra), modification: date(inode.mtime, inode.mtimeExtra),
                creation: date(inode.crtime, inode.crtimeExtra)),
            xattrs: try extendedAttributes(inode))
    }

    /// The inode's spare space holds attributes after a 4-byte magic; its attribute block holds
    /// them after a 32-byte header. `system.data` only marks inline file data.
    private func extendedAttributes(_ inode: EXT4.Inode) throws -> [String: Data] {
        var result: [String: Data] = [:]
        let inline = withUnsafeBytes(of: inode.inlineXattrs) { Array($0) }
        if inline.contains(where: { $0 != 0 }) {
            try parseExtendedAttributes(inline, entries: 4, values: 4, into: &result)
        }
        let block = UInt64(inode.xattrBlockHigh) << 32 | UInt64(inode.xattrBlockLow)
        if block != 0 {
            try device.seek(toOffset: block * blockSize)
            guard let data = try device.read(upToCount: Int(blockSize)), data.count == Int(blockSize) else {
                throw APIError(502, "image extended attributes could not be read")
            }
            try parseExtendedAttributes(Array(data), entries: 32, values: 0, into: &result)
        }
        result["system.data"] = nil
        return result
    }

    /// Targets under 60 bytes are stored in the inode; longer ones in its first data block.
    private func linkTarget(_ inode: EXT4.Inode) throws -> String {
        let size = Int(UInt64(inode.sizeHigh) << 32 | UInt64(inode.sizeLow))
        let block = withUnsafeBytes(of: inode.block) { Array($0) }
        guard size >= 60 || inode.flags & 0x80000 != 0 else {
            return String(decoding: block.prefix(size), as: UTF8.self)
        }
        guard size <= 4096 else { throw APIError(502, "image symlink target is too long") }
        func le32(_ offset: Int) -> UInt64 {
            UInt64(block[offset]) | UInt64(block[offset + 1]) << 8 | UInt64(block[offset + 2]) << 16
                | UInt64(block[offset + 3]) << 24
        }
        var physical: UInt64
        if inode.flags & 0x80000 != 0 {
            // Extent header (magic 0xF30A, depth 0), then the first extent's start block.
            guard block[0] == 0x0A, block[1] == 0xF3, block[6] == 0, block[7] == 0, block[2] | block[3] != 0 else {
                throw APIError(502, "unsupported image symlink layout")
            }
            physical = (UInt64(block[18]) | UInt64(block[19]) << 8) << 32 | le32(20)
        } else {
            physical = le32(0)
        }
        guard physical > 0 else { throw APIError(502, "unsupported image symlink layout") }
        try device.seek(toOffset: physical * blockSize)
        guard let bytes = try device.read(upToCount: size), bytes.count == size else {
            throw APIError(502, "image symlink target could not be read")
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// ext4 attribute entries: name length, name index, value offset (from `values`), value inode,
/// value size and hash, then the name padded to four bytes. Four zero bytes end the list.
func parseExtendedAttributes(_ buffer: [UInt8], entries: Int, values: Int, into result: inout [String: Data]) throws {
    func le16(_ i: Int) -> Int { Int(buffer[i]) | Int(buffer[i + 1]) << 8 }
    func le32(_ i: Int) -> Int { le16(i) | le16(i + 2) << 16 }
    guard buffer.count >= max(entries, 4), le32(0) == 0xEA02_0000 else {
        throw APIError(502, "image extended attributes have no header")
    }
    var offset = entries
    while offset + 4 <= buffer.count, le32(offset) != 0 {
        guard offset + 16 <= buffer.count else { throw APIError(502, "image extended attribute is truncated") }
        let nameLength = Int(buffer[offset])
        let valueOffset = le16(offset + 2)
        let valueSize = le32(offset + 8)
        let nameStart = offset + 16
        guard le32(offset + 4) == 0 else { throw unsupported("image extended attributes stored in their own inode") }
        guard nameStart + nameLength <= buffer.count, values + valueOffset + valueSize <= buffer.count else {
            throw APIError(502, "image extended attribute is out of bounds")
        }
        let suffix = String(decoding: buffer[nameStart..<nameStart + nameLength], as: UTF8.self)
        let name = EXT4.ExtendedAttribute.decompressName(id: Int(buffer[offset + 1]), suffix: suffix)
        result[name] = Data(buffer[values + valueOffset..<values + valueOffset + valueSize])
        offset = nameStart + ((nameLength + 3) & ~3)
    }
}

/// File contents read through the ext4 reader, in the formatter's stream protocol.
final class ImageFileStream: ReadableStream {
    private let reader: EXT4.EXT4Reader
    private let path: FilePath
    private var offset: UInt64 = 0
    init(reader: EXT4.EXT4Reader, path: FilePath) {
        self.reader = reader
        self.path = path
    }
    func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength: Int) -> Int {
        guard
            let count = try? reader.readFile(
                at: path, into: UnsafeMutableRawBufferPointer(start: buffer, count: maxLength), offset: offset,
                followSymlinks: false)
        else { return -1 }
        offset += UInt64(count)
        return count
    }
}

/// Replaces an empty ext4 volume disk with one holding `entries`, owners and extended
/// attributes included. The volume's top directory gets the source's owner and mode but not
/// its attributes: Apple's formatter creates that root itself and cannot add them later.
func populateLinuxVolume(
    _ disk: String, size: UInt64, tree: ImageTree, source: String, entries: [ImageTreeEntry]
) throws {
    let staged = disk + ".copy-up"
    unlink(staged)
    let fd = open(staged, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    close(fd)
    do {
        let formatter = try EXT4.Formatter(
            FilePath(staged), minDiskSize: size, journal: .init(size: 4 * 1024 * 1024, defaultMode: .ordered))
        try formatter.unlink(path: FilePath("/lost+found"))
        for entry in entries {
            let target = FilePath("/" + entry.path)
            switch entry.kind {
            case .directory:
                try formatter.create(
                    path: target, mode: EXT4.Inode.Mode(.S_IFDIR, entry.mode), ts: entry.times, uid: entry.uid,
                    gid: entry.gid, xattrs: entry.xattrs)
            case .file:
                try formatter.create(
                    path: target, mode: EXT4.Inode.Mode(.S_IFREG, entry.mode), ts: entry.times,
                    buf: tree.contents(tree.join(source, entry.path)), uid: entry.uid, gid: entry.gid,
                    xattrs: entry.xattrs)
            case .symlink(let link):
                try formatter.create(
                    path: target, link: FilePath(link), mode: EXT4.Inode.Mode(.S_IFLNK, 0o777), ts: entry.times,
                    uid: entry.uid, gid: entry.gid, xattrs: entry.xattrs)
            case .hardlink(let first):
                try formatter.link(link: target, target: FilePath("/" + first))
            }
        }
        try formatter.close()
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: staged))
        try handle.synchronize()
        try handle.close()
        guard rename(staged, disk) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    } catch {
        unlink(staged)
        throw error
    }
}

/// Create a pod-owned disk with Docker's initial image-directory contents. Publish only
/// the finished disk, without replacing a volume left by an earlier or concurrent up.
public func seedPodVolume(rootfs: String, destination: String, output: String, sizeMiB: UInt64) throws {
    guard [rootfs, destination, output].allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }),
        output != "/", !destination.split(separator: "/").contains(".."),
        let size = try linuxVolumeSize(["type": "ext4", "size": .string("\(sizeMiB)M")])
    else { throw invalid("pod volume preparation requires absolute paths and a valid disk size") }
    let parent = URL(fileURLWithPath: output).deletingLastPathComponent()
    let work = parent.appendingPathComponent(".pod-volume-" + UUID().uuidString)
    try FileManager.default.createDirectory(
        at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: work) }
    let staged = work.appendingPathComponent("disk").path
    let tree = try ImageTree(rootfs: rootfs)
    if let entries = try tree.entries(at: destination) {
        try populateLinuxVolume(staged, size: size, tree: tree, source: destination, entries: entries)
    } else {
        try formatLinuxVolume(staged, size: size)
    }
    guard link(staged, output) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

/// Copies `entries` into an empty shared host directory. VirtioFS shares cannot keep Linux
/// owners or extended attributes, and setuid, setgid and sticky bits are dropped on the host.
func populateHostVolume(_ root: String, tree: ImageTree, source: String, entries: [ImageTreeEntry]) throws {
    func fail() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    var directories: [(String, ImageTreeEntry)] = []
    for entry in entries {
        let target = entry.path.isEmpty ? root : root + "/" + entry.path
        switch entry.kind {
        case .directory:
            if !entry.path.isEmpty { guard mkdir(target, 0o700) == 0 else { throw fail() } }
            directories.append((target, entry))
        case .file:
            let fd = open(target, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw fail() }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            let stream = tree.contents(tree.join(source, entry.path))
            var buffer = [UInt8](repeating: 0, count: 1 << 20)
            while true {
                let count = buffer.withUnsafeMutableBufferPointer { stream.read($0.baseAddress!, maxLength: $0.count) }
                guard count >= 0 else { throw APIError(502, "image file could not be read: \(entry.path)") }
                if count == 0 { break }
                try handle.write(contentsOf: buffer[0..<count])
            }
            guard fchmod(fd, mode_t(entry.mode & 0o777)) == 0 else { throw fail() }
            try handle.close()
            try FileManager.default.setAttributes([.modificationDate: entry.times.modification], ofItemAtPath: target)
        case .symlink(let link):
            guard symlink(link, target) == 0 else { throw fail() }
        case .hardlink(let first):
            guard link(root + "/" + first, target) == 0 else { throw fail() }
        }
    }
    // Directory modes last, so a read-only directory can still receive its children.
    for (target, entry) in directories.reversed() {
        guard chmod(target, mode_t(entry.mode & 0o777)) == 0 else { throw fail() }
        try FileManager.default.setAttributes([.modificationDate: entry.times.modification], ofItemAtPath: target)
    }
}

extension Gateway {
    /// Called after native creation. Volumes no container has mounted are empty; a host
    /// directory that gained files outside DockAir is left alone.
    func copyImageContent(_ record: ContainerRecord) async throws {
        let snapshot = store.snapshot()
        // A new database bind disk gets only its root's owner and mode: Moby never copies image
        // content into a bind mount.
        let targets = record.mounts.filter {
            ($0.type == "volume" || ($0.type == "bind" && $0.filesystem == "ext4"))
                && snapshot.pristineVolumes.contains($0.name)
        }
        guard !targets.isEmpty, let rootfs = try await runtime.rootFilesystem(record) else { return }
        let sizes = try targets.map {
            try linuxVolumeSize(snapshot.volumes[$0.name]?["Options"] ?? [:]) ?? automaticVolumeSize
        }
        try await Task.detached {
            let tree = try ImageTree(rootfs: rootfs)
            for (mount, size) in zip(targets, sizes) {
                guard var entries = try tree.entries(at: mount.destination) else { continue }
                if mount.type == "bind" { entries = Array(entries.prefix(1)) }
                if mount.filesystem == "ext4" {
                    try populateLinuxVolume(
                        mount.source, size: size, tree: tree, source: mount.destination, entries: entries)
                } else if try FileManager.default.contentsOfDirectory(atPath: mount.source).isEmpty {
                    try populateHostVolume(mount.source, tree: tree, source: mount.destination, entries: entries)
                }
            }
        }.value
    }
}
