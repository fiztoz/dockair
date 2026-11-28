import Darwin
import Foundation

/// Canonical, reserved domain used by the loopback server and its macOS resolver.
public func hostDNSZone(_ raw: String) throws -> String {
    let name = raw.hasSuffix(".") ? String(raw.dropLast()) : raw
    let labels = name.split(separator: ".", omittingEmptySubsequences: false)
    guard name.utf8.count <= 253, labels.count >= 2, labels.last?.lowercased() == "test",
        labels.allSatisfy({ label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy {
                    (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
                }
        })
    else { throw invalid("host DNS zone must be a DNS subdomain of .test, for example dockair.test") }
    return name.lowercased()
}

public enum HostDNSResolverAction: Sendable { case install, remove, status }

/// Returns whether this exact zone and port are installed after the operation.
public func configureHostDNSResolver(_ action: HostDNSResolverAction, zone: String, port: Int) throws -> Bool {
    if action != .status, geteuid() != 0 { throw invalid("installing or removing a macOS resolver requires sudo") }
    return try configureHostDNSResolver(
        action, zone: zone, port: port,
        directory: URL(fileURLWithPath: "/private/etc/resolver"), owner: 0)
}

private func resolverError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

private func resolverEntry(_ directory: Int32, _ name: String) throws -> stat? {
    var info = stat()
    if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info }
    if errno == ENOENT { return nil }
    throw resolverError()
}

private func resolverDirectory(_ fd: Int32, owner: uid_t) throws {
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw resolverError() }
    guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == owner, info.st_mode & 0o022 == 0 else {
        throw conflict("unexpected ownership or permissions on resolver directory")
    }
}

/// resolver(5) uses the file name by default. Its first explicit domain directive overrides that name.
private func resolverDomain(_ dir: Int32, name: String, info: stat) throws -> String? {
    let fd = openat(dir, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    if fd < 0 && (errno == ENOENT || errno == ELOOP) { return nil }
    guard fd >= 0 else { throw resolverError() }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var opened = stat()
    guard fstat(fd, &opened) == 0 else { throw resolverError() }
    guard opened.st_mode & S_IFMT == S_IFREG, info.st_dev == opened.st_dev, info.st_ino == opened.st_ino else {
        throw conflict("resolver directory changed while checking its domains")
    }
    // configd treats words as C strings and reads logical lines. Bound retained bytes
    // per line, while consuming long comments and embedded NULs through their newline.
    var prefix = [UInt8]()
    func explicitDomain() -> String? {
        guard prefix.first == 68 || prefix.first == 100 else { return nil }
        let line = String(decoding: prefix.prefix(while: { $0 != 0 }), as: UTF8.self)
        let words = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
        guard words.count > 1, words[0].lowercased() == "domain" else { return nil }
        return String(words[1].reversed().drop(while: { $0 == "." }).reversed()).lowercased()
    }
    while let chunk = try handle.read(upToCount: 16384), !chunk.isEmpty {
        for byte in chunk {
            if byte == 10 {
                if let domain = explicitDomain() { return domain }
                prefix.removeAll(keepingCapacity: true)
            } else if prefix.count < 4096 {
                prefix.append(byte)
            }
        }
    }
    return explicitDomain() ?? name.lowercased()
}

private func checkResolverConflicts(_ dir: Int32, zone: String) throws {
    let fd = dup(dir)
    guard fd >= 0 else { throw resolverError() }
    guard let entries = fdopendir(fd) else {
        let error = resolverError()
        close(fd)
        throw error
    }
    defer { closedir(entries) }
    while true {
        errno = 0
        guard let entry = readdir(entries) else {
            if errno != 0 { throw resolverError() }
            return
        }
        let name = withUnsafeBytes(of: entry.pointee.d_name) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) }
        guard let name else { throw conflict("could not check the names of all resolver files") }
        if name == "." || name == ".." || name == zone { continue }
        if name.lowercased() == "containerization." + zone {
            throw conflict("Apple Container already has a resolver for \(zone)")
        }
        guard let info = try resolverEntry(dir, name), info.st_mode & S_IFMT == S_IFREG else { continue }
        if try resolverDomain(dir, name: name, info: info) == zone {
            throw conflict("another macOS resolver already claims \(zone): \(name)")
        }
    }
}

private func resolverConfiguration(zone: String, port: Int, info: stat) -> Data {
    // A copied configuration belongs to its installer. Bind the signature to our original
    // file so that a byte-for-byte replacement is never mistaken for our file at removal.
    let birth = info.st_birthtimespec
    let marker = "# Managed by DockAir host-dns \(info.st_ino).\(birth.tv_sec).\(birth.tv_nsec)\n"
    return Data((marker + "domain \(zone)\nnameserver 127.0.0.1\nport \(port)\n").utf8)
}

/// Reads only a bounded, owned regular file and pins its identity through removal.
private func verifiedResolver(_ dir: Int32, name: String, zone: String, port: Int, owner: uid_t) throws -> FileHandle? {
    guard let before = try resolverEntry(dir, name) else { return nil }
    guard before.st_mode & S_IFMT == S_IFREG, before.st_uid == owner, before.st_mode & 0o022 == 0,
        before.st_nlink == 1, before.st_size <= 1024
    else { throw conflict("resolver path is occupied or unsafe: \(zone)") }
    let fd = openat(dir, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw resolverError() }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw resolverError() }
    let expected = resolverConfiguration(zone: zone, port: port, info: info)
    guard before.st_dev == info.st_dev, before.st_ino == info.st_ino,
        info.st_size == expected.count, info.st_mode == before.st_mode, info.st_uid == owner, info.st_nlink == 1,
        try handle.read(upToCount: expected.count + 1) == expected
    else {
        throw conflict("resolver differs from the requested DockAir zone or port: \(zone)")
    }
    return handle
}

func configureHostDNSResolver(_ action: HostDNSResolverAction, zone: String, port: Int, directory: URL, owner: uid_t)
    throws -> Bool
{
    let zone = try hostDNSZone(zone)
    guard (1...65535).contains(port) else { throw invalid("host DNS port must be between 1 and 65535") }
    // Apple owns this resolver filename prefix regardless of the domain inside the file.
    guard !zone.hasPrefix("containerization.") else {
        throw invalid("resolver filename prefix containerization. is reserved by Apple")
    }
    let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    let parent = open(directory.deletingLastPathComponent().path, directoryFlags)
    guard parent >= 0 else { throw resolverError() }
    defer { close(parent) }
    try resolverDirectory(parent, owner: owner)
    let component = directory.lastPathComponent
    let created = action == .install && mkdirat(parent, component, 0o755) == 0
    if action == .install && !created && errno != EEXIST { throw resolverError() }
    let dir = openat(parent, component, directoryFlags)
    if dir < 0 && errno == ENOENT && action != .install { return false }
    guard dir >= 0 else { throw resolverError() }
    defer { close(dir) }
    try resolverDirectory(dir, owner: owner)
    if created, fchmod(dir, 0o755) != 0 { throw resolverError() }
    guard flock(dir, action == .status ? LOCK_SH : LOCK_EX) == 0 else { throw resolverError() }
    if action != .remove { try checkResolverConflicts(dir, zone: zone) }
    if let current = try verifiedResolver(dir, name: zone, zone: zone, port: port, owner: owner) {
        guard action == .remove else { return true }
        // Other resolver managers do not acquire our advisory lock. Move without overwriting,
        // verify the exact inode and contents we took, then remove only our private entry.
        let staged = ".dockair-resolver-" + UUID().uuidString
        guard renameatx_np(dir, zone, parent, staged, UInt32(RENAME_EXCL)) == 0 else { throw resolverError() }
        do {
            var held = stat()
            guard fstat(current.fileDescriptor, &held) == 0,
                let moved = try resolverEntry(parent, staged), moved.st_dev == held.st_dev, moved.st_ino == held.st_ino,
                try verifiedResolver(parent, name: staged, zone: zone, port: port, owner: owner) != nil
            else { throw conflict("resolver changed during removal") }
            guard unlinkat(parent, staged, 0) == 0 else { throw resolverError() }
        } catch {
            guard renameatx_np(parent, staged, dir, zone, UInt32(RENAME_EXCL)) == 0 else {
                throw conflict(
                    "resolver changed during removal; retained file at \(directory.deletingLastPathComponent().appendingPathComponent(staged).path)"
                )
            }
            throw error
        }
        return false
    }
    guard action == .install else { return false }
    let staged = ".dockair-resolver-" + UUID().uuidString
    // configd enumerates every file in the resolver directory, including dotfiles. Stage outside it.
    let fd = openat(parent, staged, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw resolverError() }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var installed = false
    defer {
        if !installed { _ = unlinkat(parent, staged, 0) }
        try? file.close()
    }
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw resolverError() }
    try file.write(contentsOf: resolverConfiguration(zone: zone, port: port, info: info))
    guard fchmod(fd, 0o644) == 0, fsync(fd) == 0 else { throw resolverError() }
    guard renameatx_np(parent, staged, dir, zone, UInt32(RENAME_EXCL)) == 0 else { throw resolverError() }
    installed = true
    return true
}
