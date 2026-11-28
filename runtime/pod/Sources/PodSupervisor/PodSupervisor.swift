import Darwin
import Foundation

@main
enum PodSupervisor {
    static func main() async {
        do {
            _ = umask(0o077)
            _ = signal(SIGPIPE, SIG_IGN)
            if let raw = ProcessInfo.processInfo.environment["DOCKAIR_POD_LEASE_FD"] {
                guard let fd = Int32(raw), fd >= 3, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
                    throw Failure("invalid inherited pod lease")
                }
            }
            let args = CommandLine.arguments
            if args.count == 4 && args[1] == "--create-volume", let size = UInt64(args[3]) {
                try createVolume(path: args[2], sizeMiB: size)
                return
            }
            try require(args.count == 2, "usage: PodSupervisor ABSOLUTE_WORKDIR | --create-volume NEW_IMAGE SIZE_MIB")
            try await serve(in: privateDirectory(args[1]))
        } catch {
            FileHandle.standardError.write(Data("PodSupervisor: \(error)\n".utf8))
            exit(1)
        }
    }

    static func serve(in work: String) async throws {
        let fd = Darwin.open(work + "/config.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posix("open pod configuration") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
            info.st_mode & 0o777 == 0o600, info.st_nlink == 1, info.st_size <= 1 << 20
        else {
            throw Failure("config.json must be a private user-owned mode 0600 file, up to 1 MiB")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure("this configuration is already in use") }
        let config = try JSONDecoder().decode(Configuration.self, from: file.readToEnd() ?? Data())
        try config.validate(in: work)
        let control = work + "/control.sock"
        var entry = stat()
        try require(lstat(control, &entry) != 0 && errno == ENOENT, "control socket path is already occupied")
        let log = Darwin.open(work + "/kernel.log", O_CREAT | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard log >= 0 else { throw posix("open private boot log") }
        let safeLog =
            fstat(log, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
            && info.st_mode & 0o777 == 0o600 && info.st_uid == geteuid() && info.st_nlink == 1
        Darwin.close(log)
        try require(safeLog, "kernel.log must be a private, regular file in the work directory")
        let supervisor = try Supervisor(plan: config, work: work)
        let done = AsyncStream<Void>.makeStream()
        let finish: @Sendable () -> Void = { done.continuation.finish() }
        let signals = [SIGTERM, SIGINT].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number)
            source.setEventHandler(handler: finish)
            source.activate()
            return source
        }
        defer {
            for source in signals { source.cancel() }
        }
        try await supervisor.boot()
        do {
            let socket = try ControlSocket(path: control)
            await socket.serve(supervisor, until: done.stream, finish: finish)
            try await supervisor.stop()
        } catch {
            try? await supervisor.stop()
            throw error
        }
    }
}
