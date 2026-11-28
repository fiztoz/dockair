import ContainerAPIClient
import CoreServices
import Darwin
import Foundation

struct MirrorEntry: Equatable {
    let device: dev_t
    let inode: ino_t
    /// Directories have no payload.
    let data: Data?
}

typealias MirrorTree = [String: MirrorEntry]

/// Traverse by directory descriptor so a rename or symlink swap cannot redirect a file read.
func mirrorSnapshot(_ root: Int32) throws -> MirrorTree {
    var tree = MirrorTree()
    var totalBytes = 0
    func visit(_ parent: Int32, prefix: String, depth: Int) throws {
        let fd = openat(parent, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard let dir = fdopendir(fd) else {
            close(fd)
            throw POSIXError(.EIO)
        }
        defer { closedir(dir) }
        while true {
            errno = 0
            guard let entry = readdir(dir) else {
                guard errno == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                break
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
            }
            guard let name else { throw invalid("file watch requires UTF-8 names") }
            if name == "." || name == ".." { continue }
            let path = prefix.isEmpty ? name : prefix + "/" + name
            guard tree.count < 10000, depth <= 64, path.utf8.count < 4096 else {
                throw invalid("file watch source exceeds tree limits")
            }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let kind = info.st_mode & S_IFMT
            if kind == S_IFLNK { continue }
            guard kind == S_IFDIR || kind == S_IFREG else {
                throw invalid("unsupported file type in watch source: " + path)
            }
            let child = openat(
                fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (kind == S_IFDIR ? O_DIRECTORY : 0))
            guard child >= 0 else {
                if errno == ENOENT || errno == ELOOP { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            defer { close(child) }
            guard fstat(child, &info) == 0, info.st_mode & S_IFMT == kind else { throw POSIXError(.EAGAIN) }
            var data: Data?
            if kind == S_IFREG {
                let limit = min(4 << 20, (64 << 20) - totalBytes)
                guard info.st_size <= limit else { throw invalid("file watch byte limit exceeded at " + path) }
                let bytes =
                    try FileHandle(fileDescriptor: child, closeOnDealloc: false).read(upToCount: limit + 1) ?? Data()
                guard bytes.count <= limit else { throw invalid("file watch byte limit exceeded at " + path) }
                data = bytes
                totalBytes += bytes.count
            }
            guard
                tree.updateValue(MirrorEntry(device: info.st_dev, inode: info.st_ino, data: data), forKey: path) == nil
            else {
                throw invalid("watch source contains indistinguishable names: " + path)
            }
            if kind == S_IFDIR { try visit(child, prefix: path, depth: depth + 1) }
        }
    }
    try visit(root, prefix: "", depth: 1)
    return tree
}

/// Preserve a simple file rename as a rename on Linux. More complex moves converge via delete/create.
func mirrorChanges(from old: MirrorTree, to next: MirrorTree) -> [JSON] {
    func dropped(_ path: String, _ item: MirrorEntry) -> Bool {
        guard let new = next[path] else { return true }
        return (new.data == nil) != (item.data == nil)
    }
    var removed = Set(old.compactMap { dropped($0.key, $0.value) ? $0.key : nil })
    var created: Set<String> = []
    var renames: [JSON] = []
    let movedFiles = Dictionary(
        grouping: removed.filter { next[$0] == nil && old[$0]?.data != nil }, by: { old[$0]!.inode })
    for (path, entry) in next.sorted(by: { $0.key < $1.key }) where old[path] == nil && entry.data != nil {
        guard let matches = movedFiles[entry.inode], matches.count == 1, let source = matches.first,
            removed.contains(source), old[source] == entry,
            !removed.contains(where: { source.hasPrefix($0 + "/") })
        else { continue }
        removed.remove(source)
        created.insert(path)
        renames.append(["op": "rename", "path": .string(source), "to": .string(path)])
    }
    let removals: [JSON] = removed.sorted(by: >).map { ["op": "remove", "path": .string($0)] }
    var directories: [JSON] = []
    var files: [JSON] = []
    for (path, entry) in next.sorted(by: { $0.key < $1.key }) {
        if let data = entry.data {
            if !created.contains(path) && old[path] != entry {
                files.append(["op": "put", "path": .string(path), "data": .string(data.base64EncodedString())])
            }
        } else if old[path] == nil || old[path]?.data != nil {
            directories.append(["op": "mkdir", "path": .string(path)])
        }
    }
    return removals + directories + renames + files
}

private final class FileEventSink {
    let continuation: AsyncStream<Void>.Continuation
    let matching: [String]
    init(_ continuation: AsyncStream<Void>.Continuation, matching: [String]) {
        self.continuation = continuation
        self.matching = matching
    }

    func receive(_ count: Int, paths: UnsafeMutableRawPointer, flags: UnsafePointer<FSEventStreamEventFlags>) {
        // A dropped/coalesced subtree needs a full rescan. A parent subscription also notices
        // replacement of the watched root, without rescanning this project for a sibling's edits.
        let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
        for i in 0..<count {
            if matching.isEmpty || flags[i] & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
                continuation.yield(())
                return
            }
            let path = String(cString: names[i])
            if matching.contains(where: {
                $0 == "/" || path == "/" || $0 == path || path.hasPrefix($0 + "/") || $0.hasPrefix(path + "/")
            }) {
                continuation.yield(())
                return
            }
        }
    }
}

final class FileChanges {
    let stream: AsyncStream<Void>
    private let sink: FileEventSink
    private let queue = DispatchQueue(label: "io.dockair.file-watch")
    private var events: FSEventStreamRef?

    init(paths: [String], matching: [String] = []) throws {
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        stream = pair.stream
        sink = FileEventSink(pair.continuation, matching: matching)
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(sink).toOpaque(), retain: nil, release: nil, copyDescription: nil
        )
        guard
            let events = FSEventStreamCreate(
                nil,
                { _, context, count, paths, flags, _ in
                    if let context {
                        Unmanaged<FileEventSink>.fromOpaque(context).takeUnretainedValue().receive(
                            count, paths: paths, flags: flags)
                    }
                }, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.05,
                UInt32(
                    kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer
                        | kFSEventStreamCreateFlagWatchRoot))
        else {
            throw invalid("could not create host file-event stream")
        }
        self.events = events
        FSEventStreamSetDispatchQueue(events, queue)
        guard FSEventStreamStart(events) else { throw invalid("could not start host file-event stream") }
    }

    deinit {
        if let events {
            FSEventStreamStop(events)
            FSEventStreamInvalidate(events)
            queue.sync {}
            FSEventStreamRelease(events)
        }
        sink.continuation.finish()
    }
}

private func sendMirror(_ message: JSON, to connection: FileHandle) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    let payload = try encoder.encode(message)
    guard payload.count <= 8 << 20 else { throw invalid("file watch frame exceeds 8 MiB") }
    var length = UInt32(payload.count).bigEndian
    try connection.write(contentsOf: withUnsafeBytes(of: &length) { Data($0) })
    try connection.write(contentsOf: payload)
    func read(_ count: Int) throws -> Data {
        var result = Data()
        while result.count < count {
            guard let part = try connection.read(upToCount: count - result.count), !part.isEmpty else {
                throw APIError(502, "guest receiver closed the connection")
            }
            result.append(part)
        }
        return result
    }
    let size = try read(4).reduce(0) { $0 * 256 + Int($1) }
    guard (1...8192).contains(size) else { throw invalid("invalid guest receiver reply size") }
    let reply = try JSON.decode(read(size))
    guard reply["ok"] == true else { throw APIError(502, "guest receiver: " + reply["error"].string) }
}

public func watchGuestFiles(socket: String, container: String, source: String) async throws {
    try checkName(container, limit: nil)
    let inspection = try await requestDaemon(socket: socket, path: "/containers/" + container + "/json")
    guard inspection.status == 200 else { throw APIError(inspection.status, "could not inspect watch target") }
    let id = try JSON.decode(inspection.body)["Id"].string
    let runtime = try await NativeRuntime()
    let targets = try await runtime.containers().filter {
        !id.isEmpty && $0["configuration"]["labels"]["io.dockair.id"].string == id && containerState($0) == "running"
    }
    guard targets.count == 1, let target = targets.first, let name = target["id"].optionalString,
        let start = target["status"]["startedDate"].optionalString
    else {
        throw conflict("file watch requires one running DockAir-owned container")
    }
    let path = URL(fileURLWithPath: source).resolvingSymlinksInPath().path
    let root = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard root >= 0 else { throw invalid("could not open watch source") }
    defer { close(root) }
    var rootInfo = stat()
    guard fstat(root, &rootInfo) == 0 else { throw POSIXError(.EIO) }
    let changes = try FileChanges(paths: [path])
    defer { withExtendedLifetime(changes) {} }
    var tree = try mirrorSnapshot(root)
    let connection = try await ContainerClient().dial(id: name, port: 4040)
    defer { try? connection.close() }
    // The native name could have been reused while we scanned or dialed. The open socket
    // stays bound to that VM; confirm the same owned run before sending any source bytes.
    let current = try await runtime.container(name)
    guard current["configuration"]["labels"]["io.dockair.id"].string == id,
        current["status"]["startedDate"].optionalString == start, containerState(current) == "running"
    else { throw conflict("watch target changed before the file transfer") }
    var timeout = timeval(tv_sec: 15, tv_usec: 0)
    for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
        guard
            setsockopt(
                connection.fileDescriptor, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
                == 0
        else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
    try sendMirror(["op": "begin", "container": .string(name)], to: connection)
    for update in mirrorChanges(from: [:], to: tree) { try sendMirror(update, to: connection) }
    print("Watching \(path) for \(container) at /.dockair-sync")
    for await _ in changes.stream {
        try Task.checkCancellation()
        var current = stat()
        guard lstat(path, &current) == 0, current.st_dev == rootInfo.st_dev, current.st_ino == rootInfo.st_ino else {
            throw conflict("watch source directory was moved or replaced")
        }
        let next = try mirrorSnapshot(root)
        for update in mirrorChanges(from: tree, to: next) { try sendMirror(update, to: connection) }
        tree = next
    }
}
