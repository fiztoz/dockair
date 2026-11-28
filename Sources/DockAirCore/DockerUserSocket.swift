import Darwin
import Foundation

private let socketAlias = "docker.sock"

/// Link an explicitly selected gateway into Docker's conventional per-user socket location.
/// Two directory entries share the same symlink inode. A foreign link to the same destination
/// has a different inode and therefore never qualifies for removal.
public func configureDockerUserSocket(socket: String, home: URL, install: Bool) async throws -> String {
    let parent = home.appendingPathComponent(".docker/run")
    let alias = parent.appendingPathComponent(socketAlias).path
    let target = try await socketTarget(socket, alias: alias, owner: geteuid(), install: install)
    var directory = open(home.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard directory >= 0 else { throw socketSystemError() }
    defer { close(directory) }
    for component in [".docker", "run"] {
        if install && mkdirat(directory, component, 0o700) != 0 && errno != EEXIST { throw socketSystemError() }
        let child = openat(directory, component, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        if child < 0 && errno == ENOENT && !install { return alias }
        guard child >= 0 else { throw socketSystemError() }
        close(directory)
        directory = child
        var info = stat()
        guard fstat(child, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            throw conflict("user socket directories must be user-owned and unwritable by other users")
        }
    }
    return try configureAlias(
        directory, parent: parent, target: target, receipt: ".dockair-user-socket", install: install)
}

/// Expose the selected user's gateway to clients that open Docker's conventional system socket.
public func configureDockerSystemSocket(socket: String, install: Bool) async throws -> String {
    guard geteuid() == 0 else {
        throw invalid("system-socket requires administrator privileges; run this command with sudo")
    }
    let sudoUser = ProcessInfo.processInfo.environment["SUDO_UID"]
    let owner = sudoUser.flatMap { uid_t($0) } ?? geteuid()
    return try await configureSystemAlias(
        socket: socket, parent: URL(fileURLWithPath: "/private/var/run", isDirectory: true),
        gatewayOwner: owner, install: install)
}

func configureSystemAlias(socket: String, parent: URL, gatewayOwner: uid_t, install: Bool) async throws -> String {
    guard socket.hasPrefix("/") else { throw invalid("system-socket requires an absolute --socket path") }
    let alias = parent.appendingPathComponent(socketAlias).path
    let target = try await socketTarget(socket, alias: alias, owner: gatewayOwner, install: install)
    let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard directory >= 0 else { throw socketSystemError() }
    defer { close(directory) }
    var info = stat()
    guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o002 == 0 else {
        throw conflict("unexpected ownership or permissions on system socket directory")
    }
    return try configureAlias(
        directory, parent: parent, target: target, receipt: ".dockair-system-socket", install: install)
}

private func socketTarget(_ socket: String, alias: String, owner: uid_t, install: Bool) async throws -> String {
    // Keep the target stable across gateway stops, including when /tmp is spelled /private/tmp.
    let url = URL(fileURLWithPath: socket)
    let target = url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent)
        .path
    guard target != alias, alias.utf8.count <= 103, target.utf8.count <= 103 else {
        throw invalid("invalid Docker socket alias or target")
    }
    if install {
        var info = stat()
        guard lstat(target, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == owner else {
            throw invalid("expected a running DockAir socket owned by the selected user at " + target)
        }
        let response = try await requestDaemon(socket: target)
        guard response.status == 200, try JSON.decode(response.body)["integration"].string == "XPC" else {
            throw invalid("the target is not a DockAir gateway: " + target)
        }
    }
    return target
}

func configureAlias(
    _ directory: Int32, parent: URL, target: String, receipt: String, install: Bool
) throws -> String {
    let alias = parent.appendingPathComponent(socketAlias).path
    while flock(directory, LOCK_EX | LOCK_NB) != 0 {
        if errno == EINTR { continue }
        guard errno == EWOULDBLOCK else { throw socketSystemError() }
        throw conflict("another socket alias operation is active")
    }
    // A concurrent process launch can temporarily hold a duplicate of this
    // open file description. Release at the end of the alias transaction.
    defer { _ = flock(directory, LOCK_UN) }
    let entry = try socketEntry(directory, socketAlias)
    var proof = try socketEntry(directory, receipt)
    if let proof {
        guard proof.st_mode & S_IFMT == S_IFLNK, proof.st_uid == geteuid(),
            try socketDestination(directory, receipt) == target
        else {
            throw conflict("the socket alias is registered for another target, or the registration path is occupied")
        }
    }
    if let entry {
        guard let proof, entry.st_ino == proof.st_ino, entry.st_dev == proof.st_dev else {
            throw conflict("socket alias path is occupied by a different resource: \(alias)")
        }
        if install { return alias }
        try removeMatchingLink(
            directory, name: socketAlias, proof: proof, parent: parent)
    }
    if install {
        if proof == nil {
            guard symlinkat(target, directory, receipt) == 0 else { throw socketSystemError() }
            proof = try socketEntry(directory, receipt)
        }
        // linkat without AT_SYMLINK_FOLLOW links the symlink inode; EEXIST is a safe collision.
        guard linkat(directory, receipt, directory, socketAlias, 0) == 0 else {
            throw conflict("could not install socket alias without replacing an existing path: \(alias)")
        }
    } else if let proof {
        try removeMatchingLink(
            directory, name: receipt, proof: proof, parent: parent)
    }
    return alias
}

private func socketEntry(_ fd: Int32, _ name: String) throws -> stat? {
    var result = stat()
    if fstatat(fd, name, &result, AT_SYMLINK_NOFOLLOW) == 0 { return result }
    if errno == ENOENT { return nil }
    throw socketSystemError()
}

private func socketDestination(_ fd: Int32, _ name: String) throws -> String {
    var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
    let count = bytes.withUnsafeMutableBytes { readlinkat(fd, name, $0.baseAddress!, $0.count) }
    guard count >= 0 && count < bytes.count else { throw socketSystemError() }
    return String(decoding: bytes.prefix(count), as: UTF8.self)
}

private func removeMatchingLink(_ fd: Int32, name: String, proof: stat, parent: URL) throws {
    // Docker Desktop can change docker.sock independently of our flock. Move it without
    // overwriting anything, check the inode actually moved, and only then remove it.
    let staged = ".dockair-socket-" + UUID().uuidString
    guard renameatx_np(fd, name, fd, staged, UInt32(RENAME_EXCL)) == 0 else { throw socketSystemError() }
    let moved = try socketEntry(fd, staged)
    guard moved?.st_ino == proof.st_ino, moved?.st_dev == proof.st_dev else {
        guard renameatx_np(fd, staged, fd, name, UInt32(RENAME_EXCL)) == 0 else {
            throw conflict(
                "socket changed concurrently; preserved replacement at \(parent.appendingPathComponent(staged).path)")
        }
        throw conflict("socket alias changed during removal")
    }
    guard unlinkat(fd, staged, 0) == 0 else { throw socketSystemError() }
}

private func socketSystemError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
