import Foundation

/// A numeric Linux owner pair, as written into generated tar headers.
struct ArchiveOwner: Equatable, Hashable, Sendable {
    /// `chown(2)` reserves `(uid_t)-1`/`(gid_t)-1` to mean "leave this owner
    /// unchanged", so `UInt32.max` is never a usable owner even though it fits
    /// `uid_t`. `4294967294` is the highest ID a file can actually carry.
    static let maximumID = 4_294_967_294
    /// The reserved `UInt32.max` sentinel that no code path may accept.
    static let sentinelID = 4_294_967_295

    /// Generated metadata headers carry no ownership of their own; they only
    /// must not leak the host account that produced them.
    static let neutral = ArchiveOwner(uid: 0, gid: 0)!

    let uid: Int
    let gid: Int

    init?(uid: Int, gid: Int) {
        guard (0...Self.maximumID).contains(uid), (0...Self.maximumID).contains(gid) else { return nil }
        self.uid = uid
        self.gid = gid
    }
}

/// How an upload with `copyUIDGID=true` chooses owners for imported entries.
enum ArchiveOwnership: Equatable, Sendable {
    /// `Config.User` is empty, so Moby falls back to `defaultTarCopyOptions` and
    /// every entry keeps the numeric owner from the client archive. Directories
    /// the client archive did not list fall back to root, which is what an
    /// implicit tar extraction would have created.
    case perEntry
    /// `Config.User` names a container account, so every imported entry is
    /// re-owned to the resolved numeric identity.
    case fixed(ArchiveOwner)
}

/// `/etc/passwd` and `/etc/group` from the container's own root filesystem.
/// Host accounts are never consulted: an account must exist in the workload.
struct ArchiveIdentityTable: Equatable, Sendable {
    struct User: Equatable, Sendable {
        let name: String
        let uid: Int
        let gid: Int
    }
    struct Group: Equatable, Sendable {
        let name: String
        let gid: Int
    }

    var users: [User] = []
    var groups: [Group] = []

    init(passwd: String, group: String) {
        for line in passwd.split(separator: "\n") {
            let fields = line.split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count >= 7, !fields[0].isEmpty,
                let uid = archiveDecimalID(fields[2]), let gid = archiveDecimalID(fields[3])
            else { continue }
            users.append(User(name: String(fields[0]), uid: uid, gid: gid))
        }
        for line in group.split(separator: "\n") {
            let fields = line.split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count >= 4, !fields[0].isEmpty, let gid = archiveDecimalID(fields[2]) else { continue }
            groups.append(Group(name: String(fields[0]), gid: gid))
        }
    }

    /// Mirrors `getUIDGID` in Moby v28.5.2 `daemon/archive_tarcopyoptions_unix.go`.
    ///
    /// `user[:group]` where each part is a name or a numeric ID. An empty part
    /// defaults to root, a numeric user keeps the primary group of that account
    /// when the account exists and otherwise uses group 0, and an explicit group
    /// always overrides the primary group.
    func owner(for user: String) throws -> ArchiveOwner {
        let parts = user.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        var uid = 0
        var gid = 0
        let account = String(parts[0])
        let group = parts.count > 1 ? String(parts[1]) : ""
        if !account.isEmpty {
            if let id = try archiveEntityID(account) {
                // Resolving the primary group of a numeric UID is best effort:
                // an unknown UID keeps group 0, exactly like `docker run --user`.
                if let resolved = users.first(where: { $0.uid == id }) {
                    uid = resolved.uid
                    gid = resolved.gid
                } else {
                    uid = id
                }
            } else {
                guard let resolved = users.first(where: { $0.name == account }) else {
                    throw invalid("failed to look up user \"\(account)\" in container")
                }
                uid = resolved.uid
                gid = resolved.gid
            }
        }
        if !group.isEmpty {
            if let id = try archiveEntityID(group) {
                gid = id
            } else {
                guard let resolved = groups.first(where: { $0.name == group }) else {
                    throw invalid("failed to look up group \"\(group)\" in container")
                }
                gid = resolved.gid
            }
        }
        guard let owner = ArchiveOwner(uid: uid, gid: gid) else {
            throw invalid("archive ownership is outside the 32-bit Linux ID range")
        }
        return owner
    }
}

/// Parses a decimal ID from `/etc/passwd` or `/etc/group`.
///
/// A line carrying the `chown(2)` sentinel is dropped like any other malformed
/// line, so the account fails closed instead of resolving to `UInt32.max`.
func archiveDecimalID(_ text: Substring) -> Int? {
    guard !text.isEmpty, text.utf8.count <= 10, text.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
        let value = Int(text), (0...ArchiveOwner.maximumID).contains(value)
    else { return nil }
    return value
}

/// Moby treats a `user:group` component as a numeric ID only when it parses as an
/// unsigned 32-bit value; anything else is looked up as an account name. The
/// reserved `(id_t)-1` sentinel is a numeric parse that no owner may use, so it
/// is rejected here instead of being mistaken for an account name.
func archiveEntityID(_ text: String) throws -> Int? {
    guard !text.isEmpty, text.utf8.count <= 10, text.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
        let value = Int(text), value <= ArchiveOwner.sentinelID
    else { return nil }
    guard value <= ArchiveOwner.maximumID else {
        throw invalid("archive ownership may not use the reserved ID \(ArchiveOwner.sentinelID)")
    }
    return value
}

/// Staged paths are compared in the normalized form `extractBuild` records.
func archiveOwnershipKey(_ name: String) -> String? {
    var key = name
    while key.hasPrefix("./") { key.removeFirst(2) }
    if key.hasSuffix("/") { key.removeLast() }
    return key.isEmpty || key == "." ? nil : key
}

/// Reads one tar header field, accepting the base-256 encoding GNU tar and
/// bsdtar use for values that do not fit six octal digits.
func archiveHeaderNumber(_ header: Data, _ range: Range<Int>, allowBase256: Bool) throws -> Int {
    let raw = header[range]
    if allowBase256, let first = raw.first, first & 0x80 != 0 {
        // 0x80 marks a positive base-256 number; 0xff is its negative twin,
        // which no Linux ID may use.
        guard first == 0x80 else { throw invalid("invalid tar numeric field") }
        var value = 0
        for byte in raw.dropFirst() { value = (value << 8) | Int(byte) }
        return value
    }
    guard let text = String(data: Data(raw.prefix { $0 != 0 }), encoding: .utf8) else {
        throw invalid("invalid tar numeric field")
    }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.isEmpty || trimmed.allSatisfy({ "01234567".contains($0) }),
        let value = Int(trimmed.isEmpty ? "0" : trimmed, radix: 8)
    else { throw invalid("invalid tar numeric field") }
    return value
}

/// Encodes an eight-byte tar owner field, using base-256 beyond six octal digits.
func archiveNumericField(_ value: Int) -> Data {
    guard value > 0o777_777 else { return Data((String(format: "%06o", value) + "\0 ").utf8) }
    var bytes = Data(repeating: 0, count: 8)
    var remaining = value
    for index in stride(from: 7, through: 0, by: -1) {
        bytes[index] = UInt8(truncatingIfNeeded: remaining)
        remaining >>= 8
    }
    bytes[0] |= 0x80
    return bytes
}

func archiveSetChecksum(_ header: inout Data) throws {
    guard header.count == 512 else { throw invalid("invalid generated archive header") }
    header.replaceSubrange(148..<156, with: Data(repeating: 32, count: 8))
    let sum = header.reduce(0) { $0 + Int($1) }
    header.replaceSubrange(148..<156, with: Data((String(format: "%06o", sum) + "\0 ").utf8))
}

func archiveVerifyChecksum(_ header: Data) throws {
    guard header.count == 512 else { throw invalid("invalid generated archive header") }
    let stored = try archiveHeaderNumber(header, 148..<156, allowBase256: false)
    let computed = header.enumerated().reduce(0) { $0 + ((148..<156).contains($1.offset) ? 32 : Int($1.element)) }
    guard stored == computed else { throw invalid("invalid generated archive checksum") }
}

func archiveHeaderName(_ header: Data) -> String {
    let name = String(decoding: header[0..<100].prefix { $0 != 0 }, as: UTF8.self)
    let prefix = String(decoding: header[345..<500].prefix { $0 != 0 }, as: UTF8.self)
    return prefix.isEmpty ? name : prefix + "/" + name
}

/// Writes the numeric owner and clears the redundant account names, so a guest
/// tar cannot chown by a host account name that happens to exist in the image.
func archiveSetOwner(_ header: inout Data, _ owner: ArchiveOwner) throws {
    header.replaceSubrange(108..<124, with: archiveNumericField(owner.uid) + archiveNumericField(owner.gid))
    header.replaceSubrange(265..<329, with: Data(repeating: 0, count: 64))
    try archiveSetChecksum(&header)
}

func archiveSetSize(_ header: inout Data, _ size: Int) throws {
    guard (0...0o777_777_777_77).contains(size) else { throw invalid("invalid generated archive size") }
    header.replaceSubrange(124..<136, with: Data((String(format: "%011o", size) + " ").utf8))
    try archiveSetChecksum(&header)
}

/// Rebuilds a PAX record body without owner records, which are never forwarded.
func archiveFilterPAX(_ body: Data) throws -> (data: Data, values: [String: String]) {
    var output = Data()
    var values: [String: String] = [:]
    var offset = 0
    while offset < body.count {
        guard let space = body[offset...].firstIndex(of: 32),
            let length = Int(String(decoding: body[offset..<space], as: UTF8.self)),
            length > space - offset + 2, length <= body.count - offset, body[offset + length - 1] == 10
        else { throw invalid("invalid generated PAX record") }
        let entry = String(decoding: body[(space + 1)..<(offset + length - 1)], as: UTF8.self)
        let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw invalid("invalid generated PAX key") }
        offset += length
        let key = String(parts[0])
        let value = String(parts[1])
        if ["uid", "gid", "uname", "gname"].contains(key) { continue }
        values[key] = value
        let record = key + "=" + value
        var total = record.utf8.count + 3
        while true {
            let candidate = String(total).utf8.count + record.utf8.count + 2
            if candidate == total { break }
            total = candidate
        }
        output.append(Data((String(total) + " " + record + "\n").utf8))
    }
    return (output, values)
}

func archiveReadExactly(_ handle: FileHandle, count: Int) throws -> Data? {
    var data = Data()
    while data.count < count {
        guard let chunk = try handle.read(upToCount: count - data.count), !chunk.isEmpty else {
            guard data.isEmpty else { throw invalid("truncated generated archive") }
            return nil
        }
        data.append(chunk)
    }
    return data
}

func archiveCopyExactly(_ reader: FileHandle, to writer: FileHandle, count: Int) throws {
    var remaining = count
    while remaining > 0 {
        try Task.checkCancellation()
        let wanted = min(remaining, 1 << 20)
        guard let chunk = try reader.read(upToCount: wanted), !chunk.isEmpty else {
            throw invalid("truncated generated archive")
        }
        try writer.write(contentsOf: chunk)
        remaining -= chunk.count
    }
    let padding = (512 - count % 512) % 512
    if padding > 0 {
        guard let chunk = try archiveReadExactly(reader, count: padding) else {
            throw invalid("truncated generated archive")
        }
        try writer.write(contentsOf: chunk)
    }
}

/// Rewrites only the ownership fields of an archive DockAir generated itself.
///
/// The staged files are repacked by the host tar, whose headers carry the
/// gateway user's host uid/gid and host account names. Client-supplied headers
/// never reach this step, so sanitizing these generated fields is enough to keep
/// unknown PAX metadata away from the guest. Payload headers and the extended
/// headers in front of them are both sanitized: no generated header may carry a
/// host account name or a host ID.
func rewriteArchiveOwnership(
    from source: String, to destination: String, ownership: ArchiveOwnership, owners: [String: ArchiveOwner]
) throws {
    let reader = try FileHandle(forReadingFrom: URL(fileURLWithPath: source))
    defer { try? reader.close() }
    FileManager.default.createFile(atPath: destination, contents: nil, attributes: [.posixPermissions: 0o600])
    let writer = try FileHandle(forWritingTo: URL(fileURLWithPath: destination))
    defer { try? writer.close() }
    var pending: [String: String] = [:]
    while true {
        try Task.checkCancellation()
        guard let block = try archiveReadExactly(reader, count: 512) else {
            throw invalid("truncated generated archive")
        }
        if block.allSatisfy({ $0 == 0 }) {
            // Copy the end-of-archive marker and any padding verbatim.
            try writer.write(contentsOf: block)
            while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
                try writer.write(contentsOf: chunk)
            }
            return
        }
        var header = Data(block)
        try archiveVerifyChecksum(header)
        let type = header[156]
        let size = try archiveHeaderNumber(header, 124..<136, allowBase256: true)
        guard size >= 0, size <= maxBuildBytes else { throw invalid("invalid generated archive size") }
        if type == 120 || type == 103 {
            guard let body = try archiveReadExactly(reader, count: size) else {
                throw invalid("truncated generated archive")
            }
            let padding = (512 - size % 512) % 512
            if padding > 0 {
                guard try archiveReadExactly(reader, count: padding) != nil else {
                    throw invalid("truncated generated archive")
                }
            }
            // Global metadata is never needed by a repacked upload.
            guard type != 103 else { continue }
            let filtered = try archiveFilterPAX(body)
            try archiveSetSize(&header, filtered.data.count)
            // The host tar stamps its own uid/gid and account names on the
            // extended header too; a metadata header owns nothing, so it is
            // neutralized before the payload record below is rewritten.
            try archiveSetOwner(&header, .neutral)
            try writer.write(contentsOf: header)
            try writer.write(contentsOf: filtered.data)
            let bodyPadding = (512 - filtered.data.count % 512) % 512
            if bodyPadding > 0 { try writer.write(contentsOf: Data(repeating: 0, count: bodyPadding)) }
            pending = filtered.values
            continue
        }
        let owner: ArchiveOwner
        switch ownership {
        case .fixed(let fixed):
            owner = fixed
        case .perEntry:
            // Every header this rewrite sees was staged from a client entry, so
            // a missing owner or an ownerless path (a parent the host staging
            // invented) means the archive is not the one DockAir generated.
            // Falling back to root would silently re-own an existing parent.
            guard let key = archiveOwnershipKey(pending["path"] ?? archiveHeaderName(header)),
                let resolved = owners[key]
            else {
                throw invalid("generated archive entry has no client owner")
            }
            owner = resolved
        }
        let bodySize = pending["size"].flatMap { Int($0) } ?? size
        guard bodySize >= 0, bodySize <= maxBuildBytes else { throw invalid("invalid generated archive size") }
        pending = [:]
        try archiveSetOwner(&header, owner)
        try writer.write(contentsOf: header)
        try archiveCopyExactly(reader, to: writer, count: bodySize)
    }
}
