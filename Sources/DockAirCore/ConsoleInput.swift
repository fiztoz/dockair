import Darwin
import Foundation

/// TTY stdin uses a named FIFO. The runtime receives a read/write descriptor:
/// its own writer prevents EOF when the gateway exits. A later gateway opens a
/// separate writer. Ordinary stdin keeps pipe semantics, including real EOF.
final class ConsoleInput: Sendable {
    let fileHandleForReading: FileHandle?
    let fileHandleForWriting: FileHandle
    private let path: String?
    private let identity: (device: dev_t, inode: ino_t)?

    init() {
        let pipe = Pipe()
        fileHandleForReading = pipe.fileHandleForReading
        fileHandleForWriting = pipe.fileHandleForWriting
        path = nil
        identity = nil
    }

    init(directory: String, id: String, recovering: Bool) throws {
        let path = try Self.path(directory: directory, id: id)
        if !recovering, mkfifo(path, 0o600) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFIFO,
            info.st_uid == getuid(), info.st_mode & 0o777 == 0o600, info.st_nlink == 1
        else { throw conflict("terminal input is missing or has been replaced") }
        var reader: FileHandle?
        do {
            if !recovering {
                let fd = open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
                guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                reader = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            }
            // NONBLOCK refuses recovery if no runtime still holds the FIFO open.
            let fd = open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var opened = stat()
            guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
                opened.st_mode & S_IFMT == S_IFIFO
            else {
                try? writer.close()
                throw conflict("terminal input changed while opening")
            }
            fileHandleForReading = reader
            fileHandleForWriting = writer
            self.path = path
            identity = (info.st_dev, info.st_ino)
        } catch {
            try? reader?.close()
            if !recovering { unlink(path) }
            throw error
        }
    }

    func remove() {
        guard let path, let identity else { return }
        var info = stat()
        if lstat(path, &info) == 0, info.st_dev == identity.device, info.st_ino == identity.inode {
            unlink(path)
        }
    }

    static func path(directory: String, id: String) throws -> String {
        guard id.utf8.count == 64, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw invalid("invalid terminal identifier")
        }
        try privateDirectory(directory + "/terminals")
        return directory + "/terminals/" + id
    }

    static func remove(directory: String, id: String?) {
        guard let id, let path = try? path(directory: directory, id: id) else { return }
        var info = stat()
        if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFIFO, info.st_uid == getuid() { unlink(path) }
    }
}
