import Darwin
import Foundation

/// File metadata is enough to coalesce FSEvents into a change set. Contents are read only for uploads.
struct ComposeWatchEntry: Equatable {
    let directory: Bool
    let device: dev_t
    let inode: ino_t
    let mode: mode_t
    let size: off_t
    let seconds: Int
    let nanoseconds: Int
    let changeSeconds: Int
    let changeNanoseconds: Int

    init(_ info: stat) {
        directory = info.st_mode & S_IFMT == S_IFDIR
        device = info.st_dev
        inode = info.st_ino
        mode = info.st_mode
        // Creating an ignored child changes its parent's mtime. Only selected descendants
        // should cause a restart or build.
        size = directory ? 0 : info.st_size
        seconds = directory ? 0 : info.st_mtimespec.tv_sec
        nanoseconds = directory ? 0 : info.st_mtimespec.tv_nsec
        changeSeconds = directory ? 0 : info.st_ctimespec.tv_sec
        changeNanoseconds = directory ? 0 : info.st_ctimespec.tv_nsec
    }
}

typealias ComposeWatchTree = [String: ComposeWatchEntry]

func composeWatchSnapshot(_ rule: ComposeWatchRule) throws -> ComposeWatchTree {
    var tree: ComposeWatchTree = [:]
    func visit(_ parent: Int32, name: String, relative: String) throws {
        try Task.checkCancellation()
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let kind = info.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFDIR else { return }
        if rule.matches(relativePath: relative, isDirectory: kind == S_IFDIR) {
            guard tree.updateValue(ComposeWatchEntry(info), forKey: relative) == nil else {
                throw invalid("indistinguishable file names in watch source: " + relative)
            }
        }
        guard kind == S_IFDIR, rule.descends(into: relative) else { return }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT || errno == ENOTDIR || errno == ELOOP { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard let dir = fdopendir(fd) else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(fd)
            throw error
        }
        defer { closedir(dir) }
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                break
            }
            guard
                let child = withUnsafeBytes(
                    of: entry.pointee.d_name,
                    { bytes in
                        String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
                    })
            else { throw invalid("Compose Watch requires UTF-8 file names") }
            guard child != "." && child != ".." else { continue }
            try visit(fd, name: child, relative: relative.isEmpty ? child : relative + "/" + child)
        }
    }
    let root = URL(fileURLWithPath: rule.path)
    let parent: FileHandle
    do {
        parent = try composeWatchOpenSource(root.deletingLastPathComponent().path)
    } catch let error as POSIXError where error.code == .ENOENT || error.code == .ENOTDIR {
        return [:]
    }
    defer { try? parent.close() }
    try visit(parent.fileDescriptor, name: rule.path == "/" ? "." : root.lastPathComponent, relative: "")
    return tree
}

struct ComposeWatchDelta {
    var changed: [String] = []
    var removedFiles: [String] = []
    var removedDirectories: [String] = []
    var isEmpty: Bool { changed.isEmpty && removedFiles.isEmpty && removedDirectories.isEmpty }

    init(from old: ComposeWatchTree, to next: ComposeWatchTree) {
        // Reverse lexicographic order places every descendant before its parent for removal.
        for path in old.keys.sorted(by: >) {
            guard let before = old[path], next[path]?.directory != before.directory else { continue }
            if before.directory { removedDirectories.append(path) } else { removedFiles.append(path) }
        }
        changed = next.keys.filter { next[$0] != old[$0] }.sorted()
    }
}
