import Foundation

/// Either the unsigned or the signed byte sum, as Go's `archive/tar` accepts.
private func tarChecksumMatches(_ header: Data) -> Bool {
    var unsigned = 0
    var signed = 0
    for (index, byte) in header.enumerated() {
        let value = (148..<156).contains(index) ? 32 : Int(byte)
        unsigned += value
        signed += (148..<156).contains(index) ? 32 : Int(Int8(bitPattern: byte))
    }
    guard let stored = try? archiveHeaderNumber(header, 148..<156, allowBase256: false) else { return false }
    return stored == unsigned || stored == signed
}

/// PAX records as raw bytes: extended attribute values are binary.
private func parsePAXRecords(_ data: Data) throws -> [String: Data] {
    let bytes = [UInt8](data)
    var offset = 0
    var records: [String: Data] = [:]
    while offset < bytes.count {
        guard let space = bytes[offset...].firstIndex(of: 32), space - offset <= 10,
            bytes[offset..<space].allSatisfy({ $0 >= 48 && $0 <= 57 }),
            let length = Int(String(decoding: bytes[offset..<space], as: UTF8.self)),
            length > space - offset + 2, length <= bytes.count - offset, bytes[offset + length - 1] == 10,
            let equals = bytes[(space + 1)..<(offset + length - 1)].firstIndex(of: 61)
        else { throw invalid("invalid PAX record") }
        records[String(decoding: bytes[(space + 1)..<equals], as: UTF8.self)] = Data(
            bytes[(equals + 1)..<(offset + length - 1)])
        offset += length
    }
    return records
}

/// Walks the tar that becomes the layer blob, with bounded memory, before any
/// native resource exists. It parses the dialects rootfs tarballs use: POSIX
/// ustar with prefix, pax `x` headers, and GNU tar (`ustar  ` magic, `L`/`K`
/// long names and links, base-256 numbers). Unlike build contexts, a root
/// filesystem keeps links, device nodes and FIFOs, so they are accepted as
/// headers; nothing is ever extracted on the host. What it cannot read the way
/// Apple's layer unpacker will is rejected: headers without ustar magic, GNU
/// sparse and multi-volume entries, global PAX records, non-UTF-8 names, `..`
/// in an effective name or hardlink target, owners outside the Linux ID range,
/// and more than `entryLimit` entries. Absolute names and hardlink targets are
/// accepted, as in Moby: Apple's `preProcessPath` strips the root of both before
/// use (`Formatter+Unpack.swift` lines 99, 124 and 178-189) and rejects a
/// leading `..`.
func validateRootfsArchive(_ path: String, entryLimit: Int = maxImportEntries) throws -> RootfsArchiveSummary {
    let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    let fileSize = Int(try handle.seekToEnd())
    try handle.seek(toOffset: 0)
    var reader = RootfsReader(handle: handle, fileSize: fileSize, entryLimit: entryLimit)
    return try reader.walk()
}

private struct RootfsReader {
    let handle: FileHandle
    let fileSize: Int
    let entryLimit: Int
    var offset = 0
    var summary = RootfsArchiveSummary()
    var pax: [String: Data] = [:]
    var longName: String?
    var longLink: String?
    mutating func block() throws -> Data {
        guard offset + 512 <= fileSize, let data = try handle.read(upToCount: 512), data.count == 512 else {
            throw invalid("truncated tar archive")
        }
        offset += 512
        return data
    }
    /// The body of a metadata entry, then its padding.
    mutating func body(_ size: Int, limit: Int) throws -> Data {
        guard size <= limit, size <= fileSize - offset, let data = try handle.read(upToCount: size),
            data.count == size
        else { throw invalid("truncated or oversized tar metadata") }
        let padded = (size + 511) / 512 * 512
        guard padded <= fileSize - offset else { throw invalid("truncated tar archive") }
        offset += padded
        try handle.seek(toOffset: UInt64(offset))
        return data
    }
    mutating func skip(_ bytes: Int) throws {
        let padded = (bytes + 511) / 512 * 512
        guard padded <= fileSize - offset else { throw invalid("truncated tar archive") }
        offset += padded
        try handle.seek(toOffset: UInt64(offset))
    }
    /// Strict UTF-8 without NUL, from a header field or a long record.
    func text(_ data: Data, _ what: String) throws -> String {
        guard !data.contains(0), let value = String(data: data, encoding: .utf8) else {
            throw invalid("archive \(what) is not UTF-8")
        }
        return value
    }
    func field(_ header: Data, _ range: Range<Int>, _ what: String) throws -> String {
        try text(Data(header[range].prefix { $0 != 0 }), what)
    }
    func checkedPath(_ value: String, _ what: String) throws -> String {
        guard !value.isEmpty, value.utf8.count <= 4096, !value.split(separator: "/").contains("..") else {
            throw invalid("invalid \(what) in root filesystem archive: \(value.prefix(120))")
        }
        return value
    }

    mutating func walk() throws -> RootfsArchiveSummary {
        while true {
            try Task.checkCancellation()
            if offset == fileSize {
                // A clean end without the zero blocks is accepted, as Go's reader does.
                guard pax.isEmpty, longName == nil, longLink == nil else {
                    throw invalid("tar metadata without an entry")
                }
                return summary
            }
            let header = try block()
            if header.allSatisfy({ $0 == 0 }) {
                guard pax.isEmpty, longName == nil, longLink == nil else {
                    throw invalid("tar metadata without an entry")
                }
                // One zero block needs a second, or the end of the file.
                if offset < fileSize, !(try block()).allSatisfy({ $0 == 0 }) { throw invalid("invalid tar end marker") }
                return summary
            }
            try consume(header)
        }
    }

    mutating func consume(_ header: Data) throws {
        guard tarChecksumMatches(header) else { throw invalid("invalid tar checksum") }
        let magic = [UInt8](header[257..<265])
        let posix = magic == Array("ustar\0".utf8) + Array("00".utf8)
        let gnu = magic == Array("ustar  \0".utf8)
        guard posix || gnu else { throw invalid("unsupported tar header; expected ustar, pax or GNU format") }
        let size = try archiveHeaderNumber(header, 124..<136, allowBase256: true)
        // A base-256 size can wrap negative or reach past the file; both would
        // break the offset arithmetic below.
        guard size >= 0, size <= fileSize - offset else { throw invalid("invalid tar entry size") }
        let type = header[156]
        switch type {
        case 120:  // pax extended header for the next entry
            guard pax.isEmpty else { throw invalid("consecutive PAX headers") }
            pax = try parsePAXRecords(try body(size, limit: 1 << 20))
            guard pax["hdrcharset"] == nil else { throw invalid("archive filename is not UTF-8") }
            if pax.keys.contains(where: { $0.hasPrefix("GNU.sparse") }) {
                throw unsupported("sparse root filesystem archive entries")
            }
            return
        case 76, 75:  // GNU long name, long link target
            guard gnu else { throw invalid("GNU long name in a non-GNU tar header") }
            let bytes = try body(size, limit: 4097)
            let name = try text(Data(bytes.prefix { $0 != 0 }), "long name")
            if type == 76 {
                guard longName == nil else { throw invalid("consecutive GNU long names") }
                longName = name
            } else {
                guard longLink == nil else { throw invalid("consecutive GNU long links") }
                longLink = name
            }
            return
        case 103: throw unsupported("global PAX archive metadata")
        default: break
        }
        try entry(header, type: type, posix: posix, declaredSize: size)
    }

    mutating func entry(_ header: Data, type: UInt8, posix: Bool, declaredSize: Int) throws {
        var size = declaredSize
        summary.entries += 1
        guard summary.entries <= entryLimit else { throw invalid("root filesystem archive exceeds entry limit") }
        if let declared = pax["size"] {
            guard declared.count <= 15, declared.allSatisfy({ $0 >= 48 && $0 <= 57 }),
                let value = Int(String(decoding: declared, as: UTF8.self))
            else { throw invalid("invalid PAX size") }
            size = value
        }
        // Readers disagree on which wins, so the name checked here could differ
        // from the one the layer unpacker uses.
        guard pax["path"] == nil || longName == nil, pax["linkpath"] == nil || longLink == nil else {
            throw invalid("tar entry mixes PAX and GNU long names")
        }
        let prefix = posix ? try field(header, 345..<500, "name") : ""
        let headerName = try field(header, 0..<100, "name")
        let name: String
        if let record = pax["path"] {
            name = try text(record, "name")
        } else if let longName {
            name = longName
        } else {
            name = prefix.isEmpty ? headerName : prefix + "/" + headerName
        }
        _ = try checkedPath(name, "name")
        func linkTarget() throws -> String {
            if let record = pax["linkpath"] { return try text(record, "link target") }
            if let longLink { return longLink }
            return try field(header, 157..<257, "link target")
        }
        let link = type == 49 || type == 50 ? try linkTarget() : ""
        func number(_ key: String, _ range: Range<Int>) throws -> Int {
            if let record = pax[key] { return try archivePAXID(String(decoding: record, as: UTF8.self)) }
            return try archiveHeaderNumber(header, range, allowBase256: true)
        }
        guard ArchiveOwner(uid: try number("uid", 108..<116), gid: try number("gid", 116..<124)) != nil else {
            throw invalid("tar owner is outside the 32-bit Linux ID range")
        }
        pax = [:]
        longName = nil
        longLink = nil
        switch type {
        case 0, 48, 55:
            summary.files += 1
            try skip(size)
            return
        case 49:
            _ = try checkedPath(link, "hardlink target")
            summary.hardlinks += 1
        case 50:
            guard !link.isEmpty else { throw invalid("symlink without a target") }
            summary.symlinks += 1
        case 51, 52: summary.devices += 1
        case 53: summary.directories += 1
        case 54: summary.fifos += 1
        default: throw unsupported("tar entry type \(type) in root filesystem archives")
        }
        // Links, devices, directories and FIFOs carry no data.
        guard size == 0 else { throw invalid("tar entry other than a file has a body") }
    }
}
