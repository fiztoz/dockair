import Foundation
import Synchronization

/// Same cap as `docker load` and build contexts.
let maxImportEntries = 100_000

extension Gateway {
    /// `POST /images/create`: Moby pulls when `fromImage` is set and imports
    /// otherwise (`postImagesCreate`). A request with neither stays a pull
    /// and fails reference validation.
    func createImage(_ request: Request) async throws -> Response {
        if request.value("fromImage").isEmpty, !request.value("fromSrc").isEmpty {
            return try await importImage(request)
        }
        return try pullImage(request)
    }

    /// `docker import`: the request body is a root filesystem tar that becomes
    /// the only layer of an image whose configuration comes from `changes`.
    func importImage(_ request: Request) async throws -> Response {
        guard request.value("fromSrc") == "-" else {
            throw unsupported(
                "image import from a URL; send the archive as the request body with fromSrc=- (docker import - < rootfs.tar)"
            )
        }
        // Moby order: platform, then repo/tag, then OS, changes and the body.
        let platform = try importPlatform(request.value("platform"))
        let reference = try importReference(repo: request.value("repo"), tag: request.value("tag"))
        let normalized = try reference.map { try runtime.normalizeImageReference($0) }
        let message = request.value("message").isEmpty ? "Imported from -" : request.value("message")
        let config = mergeCommitConfig(
            try commitChanges([:], changes: request.query["changes"] ?? [], operation: "import"), image: .null)
        guard request.body.count <= maxBuildBytes else {
            throw APIError(413, "root filesystem archive exceeds 512 MiB")
        }

        let workspace = try ArchiveWorkspace(parent: store.directory)
        let staging = try stageImageLayout(in: workspace)
        let input = workspace.directory + "/input"
        let staged = workspace.directory + "/rootfs.tar"
        let blobs = staging.blobs
        let body = request.body
        let archive: String
        do {
            try body.write(to: URL(fileURLWithPath: input))
            try await stageRootfsLayer(input, to: staged)
            let layer = try await Task.detached { try moveIntoBlobs(staged, blobs: blobs) }.value
            let now = ISO8601DateFormatter().string(from: Date())
            var image: JSON = [
                "created": .string(now), "architecture": .string(platform.architecture), "os": "linux",
                "config": config, "comment": .string(message),
                "rootfs": ["type": "layers", "diff_ids": [.string(layer.digest)]],
                // Moby records neither a command nor an author for an import.
                "history": [["created": .string(now), "comment": .string(message)]],
            ]
            if !platform.variant.isEmpty { image["variant"] = .string(platform.variant) }
            archive = try await archiveSingleLayerImage(
                image: image, layer: layer, reference: normalized, staging: staging, workspace: workspace)
        } catch is DeadlineExceeded {
            throw APIError(504, "root filesystem import timed out")
        }

        let runtime = runtime
        let loaded: [LoadedImage]
        do {
            loaded = try await withTimeout(.seconds(300)) { try await runtime.loadImageDescriptions(from: archive) }
        } catch is DeadlineExceeded {
            throw APIError(504, "native image import timed out")
        }
        let id: String
        do {
            guard loaded.count == 1 else { throw APIError(502, "native image loader returned \(loaded.count) images") }
            id = try imageIdentity(try await runtime.image(loaded[0].reference))
        } catch {
            // Remove what this request created; a tag it replaced cannot be restored.
            for image in loaded { try? await runtime.deleteImage(image.reference) }
            throw error
        }
        try recordImageUpdates(loaded)
        // Moby's `ImportImage` tags first, through `TagImage`, which logs `tag`
        // for the image ID with the familiar name; `import` follows.
        if let normalized { emit("image", "tag", id, labels: ["name": .string(familiarImageName(normalized))]) }
        emit("image", "import", id, labels: ["name": .string(id)])
        withExtendedLifetime(workspace) {}
        // The CLI prints the status line, which is the full image ID.
        let status = try JSON.object(["status": .string(id)]).data() + Data([10])
        return Response(200, body: status, headers: ["Content-Type": "application/json"])
    }
}

/// distribution/reference `FamiliarString`: the default registry's `docker.io/`
/// and, for a single-component repository, `library/` are left out.
func familiarImageName(_ reference: String) -> String {
    guard reference.hasPrefix("docker.io/") else { return reference }
    let rest = String(reference.dropFirst("docker.io/".count))
    guard rest.hasPrefix("library/") else { return rest }
    let short = String(rest.dropFirst("library/".count))
    return short.contains("/") ? rest : short
}

/// Moby's `ErrImageDoesNotExist` (daemon/images/image.go): the familiar name with its default
/// tag. docker-py tells a missing image from any other 404 by the words "no such image"
/// (docker/errors.py), and pulls only then; Apple's own text has no such phrase.
func missingImage(_ reference: String) -> APIError {
    missing("image", familiarImageName((try? canonicalImageReference(reference)) ?? reference))
}

/// Moby's `httputils.RepoTagReference`, before native normalization. An empty
/// `repo` is an untagged import; `tag` replaces a tag already in `repo`.
func importReference(repo: String, tag: String) throws -> String? {
    if repo.isEmpty { return nil }
    if repo.utf8.count == 64, repo.allSatisfy({ "0123456789abcdef".contains($0) }) {
        throw invalid("invalid repository name (\(repo)), cannot specify 64-byte hexadecimal strings")
    }
    // distribution/reference `splitDockerDomain`, for the lowercase check only.
    var remainder = repo
    if let slash = repo.firstIndex(of: "/") {
        let first = String(repo[..<slash])
        if first.contains(where: { ".:".contains($0) }) || first == "localhost" || first.lowercased() != first {
            remainder = String(repo[repo.index(after: slash)...])
            if first == "docker.io" || first == "index.docker.io", !remainder.contains("/") {
                remainder = "library/" + remainder
            }
        }
    } else {
        remainder = "library/" + repo
    }
    let remote = remainder.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)[0]
    guard remote.lowercased() == remote else {
        throw invalid("invalid reference format: repository name (\(remote)) must be lowercase")
    }
    guard repo.utf8.count <= 512, repo.range(of: imageNamePattern, options: .regularExpression) != nil else {
        throw invalid("invalid reference format")
    }
    guard !repo.contains("@") else { throw invalid("cannot import digest reference") }
    var name = repo
    var current = ""
    if let colon = repo.lastIndex(of: ":"), !repo[colon...].contains("/") {
        name = String(repo[..<colon])
        current = String(repo[repo.index(after: colon)...])
    }
    if !tag.isEmpty {
        guard tag.range(of: #"^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$"#, options: .regularExpression) != nil else {
            throw invalid("invalid tag format")
        }
        return name + ":" + tag
    }
    return name + ":" + (current.isEmpty ? "latest" : current)
}

/// containerd `platforms.Parse` (v1.7.15) plus Moby's `image.CheckOS`, then the
/// platforms this gateway can run. An empty value is the host's linux/arm64.
func importPlatform(_ value: String) throws -> (architecture: String, variant: String) {
    if value.isEmpty { return ("arm64", "") }
    if value.contains("*") { throw invalid("\"\(value)\": wildcards not yet supported: invalid argument") }
    let parts = value.components(separatedBy: "/")
    for part in parts where part.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) == nil {
        throw invalid(
            "\"\(part)\" is an invalid component of \"\(value)\": platform specifier component must match \"^[A-Za-z0-9_-]+$\": invalid argument"
        )
    }
    let knownOS: Set = [
        "aix", "android", "darwin", "dragonfly", "freebsd", "hurd", "illumos", "ios", "js", "linux", "nacl",
        "netbsd", "openbsd", "plan9", "solaris", "windows", "zos",
    ]
    let knownArchitectures: Set = [
        "386", "amd64", "amd64p32", "arm", "armbe", "arm64", "arm64be", "ppc64", "ppc64le", "loong64", "mips",
        "mipsle", "mips64", "mips64le", "mips64p32", "mips64p32le", "ppc", "riscv", "riscv64", "s390", "s390x",
        "sparc", "sparc64", "wasm",
    ]
    func normalizeArchitecture(_ architecture: String, _ variant: String) -> (String, String) {
        let architecture = architecture.lowercased()
        let variant = variant.lowercased()
        switch architecture {
        case "i386": return ("386", "")
        case "x86_64", "x86-64", "amd64": return ("amd64", variant == "v1" ? "" : variant)
        case "aarch64", "arm64": return ("arm64", ["8", "v8"].contains(variant) ? "" : variant)
        case "armhf": return ("arm", "v7")
        case "armel": return ("arm", "v6")
        case "arm":
            switch variant {
            case "", "7": return ("arm", "v7")
            case "5", "6", "8": return ("arm", "v" + variant)
            default: return ("arm", variant)
            }
        default: return (architecture, variant)
        }
    }
    var os = "linux"
    var architecture = "arm64"
    var variant = ""
    switch parts.count {
    case 1:
        let single = parts[0].lowercased() == "macos" ? "darwin" : parts[0].lowercased()
        if knownOS.contains(single) {
            os = single
        } else {
            (architecture, variant) = normalizeArchitecture(parts[0], "")
            if architecture == "arm", variant == "v7" { variant = "" }
            guard knownArchitectures.contains(architecture) else {
                throw invalid("\"\(value)\": unknown operating system or architecture: invalid argument")
            }
        }
    case 2, 3:
        os = parts[0].lowercased() == "macos" ? "darwin" : parts[0].lowercased()
        (architecture, variant) = normalizeArchitecture(parts[1], parts.count == 3 ? parts[2] : "")
        if architecture == "arm", variant == "v7" { variant = "" }
        if parts.count == 3, architecture == "arm64", variant == "" { variant = "v8" }
    default:
        throw invalid("\"\(value)\": cannot parse platform specifier: invalid argument")
    }
    guard os == "linux" else { throw invalid("operating system is not supported") }
    guard ["arm64", "amd64"].contains(architecture), variant.isEmpty || (architecture == "arm64" && variant == "v8")
    else { throw unsupported("platform \(value)") }
    return (architecture, variant)
}

enum RootfsCompression: Equatable, Sendable {
    case none, gzip, bzip2, xz, zstd
}

/// Moby's `archive.DetectCompression` magic numbers.
func detectRootfsCompression(_ head: Data) -> RootfsCompression {
    let bytes = [UInt8](head.prefix(10))
    if bytes.starts(with: [0x42, 0x5a, 0x68]) { return .bzip2 }
    if bytes.starts(with: [0x1f, 0x8b, 0x08]) { return .gzip }
    if bytes.starts(with: [0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00]) { return .xz }
    // A zstd frame, or a skippable frame (0x184D2A5? little-endian) before it.
    if bytes.starts(with: [0x28, 0xb5, 0x2f, 0xfd]) { return .zstd }
    if bytes.count >= 4, bytes[0] & 0xf0 == 0x50, bytes[1] == 0x2a, bytes[2] == 0x4d, bytes[3] == 0x18 {
        return .zstd
    }
    return .none
}

struct RootfsArchiveSummary: Equatable, Sendable {
    var entries = 0
    var files = 0
    var directories = 0
    var symlinks = 0
    var hardlinks = 0
    var devices = 0
    var fifos = 0
}

/// Turns an upload into the plain tar that becomes the layer blob byte for
/// byte, then validates every entry of it. The upload is never handed to a
/// reader that guesses its format: libarchive-based tools such as `bsdtar`
/// also accept mtree (whose entries read host files), uuencode and other
/// filters. Compressed uploads are decoded by `gzip -dc` on stdin, which only
/// copies stdin to stdout, chosen by Moby's magic numbers. Output is capped at
/// `limit` bytes while it is written, which also bounds decompression bombs.
@discardableResult
func stageRootfsLayer(
    _ input: String, to output: String, limit: Int = maxBuildBytes, entryLimit: Int = maxImportEntries
) async throws -> RootfsArchiveSummary {
    let source = try FileHandle(forReadingFrom: URL(fileURLWithPath: input))
    let head = try source.read(upToCount: 512) ?? Data()
    try source.close()
    // Moby treats an empty body as an empty layer.
    if head.isEmpty {
        try Data(count: 1024).write(to: URL(fileURLWithPath: output))
        return RootfsArchiveSummary()
    }
    switch detectRootfsCompression(head) {
    case .zstd:
        throw unsupported("zstd-compressed import archives; decompress with zstd -d first")
    case .none:
        let size = (try FileManager.default.attributesOfItem(atPath: input)[.size] as? NSNumber)?.intValue ?? 0
        guard size <= limit else { throw APIError(413, "root filesystem archive exceeds 512 MiB") }
        try FileManager.default.moveItem(atPath: input, toPath: output)
    case .gzip, .bzip2, .xz:
        try await decompressRootfs(input, to: output, limit: limit)
    }
    return try await Task.detached { try validateRootfsArchive(output, entryLimit: entryLimit) }.value
}

/// `/usr/bin/gzip -dc` decodes gzip, bzip2 and xz from stdin on macOS. Any
/// nonzero exit, including a warning about trailing garbage, is a bad upload.
private func decompressRootfs(_ input: String, to output: String, limit: Int) async throws {
    guard FileManager.default.createFile(atPath: output, contents: nil, attributes: [.posixPermissions: 0o600]) else {
        throw APIError(500, "cannot stage root filesystem archive")
    }
    let sink = try FileHandle(forWritingTo: URL(fileURLWithPath: output))
    defer { try? sink.close() }
    let state = Mutex((bytes: 0, error: Data()))
    let code = try await ProcessRunner(binary: "/bin/sh", environment: ["PATH": "/usr/bin:/bin"]).stream(
        ["-c", "exec /usr/bin/gzip -dc < \"$1\"", "sh", input], timeout: .seconds(300)
    ) { stream, data in
        try state.withLock { value in
            if stream == 1 {
                guard data.count <= limit - value.bytes else {
                    throw APIError(413, "root filesystem archive exceeds 512 MiB")
                }
                value.bytes += data.count
                try sink.write(contentsOf: data)
            } else {
                value.error.append(data.prefix(max(0, 4096 - value.error.count)))
            }
        }
    }
    try Task.checkCancellation()
    guard code == 0 else {
        let message = state.withLock { String(decoding: $0.error, as: UTF8.self) }
        let line = message.split(whereSeparator: \.isNewline).first.map(String.init) ?? "exit status \(code)"
        throw invalid("malformed compressed root filesystem archive: \(line)")
    }
}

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
    var offset = 0
    var summary = RootfsArchiveSummary()
    var pax: [String: Data] = [:]
    var longName: String?
    var longLink: String?
    func block() throws -> Data {
        guard offset + 512 <= fileSize, let data = try handle.read(upToCount: 512), data.count == 512 else {
            throw invalid("truncated tar archive")
        }
        offset += 512
        return data
    }
    /// The body of a metadata entry, then its padding.
    func body(_ size: Int, limit: Int) throws -> Data {
        guard size <= limit, size <= fileSize - offset, let data = try handle.read(upToCount: size),
            data.count == size
        else { throw invalid("truncated or oversized tar metadata") }
        let padded = (size + 511) / 512 * 512
        guard padded <= fileSize - offset else { throw invalid("truncated tar archive") }
        offset += padded
        try handle.seek(toOffset: UInt64(offset))
        return data
    }
    func skip(_ bytes: Int) throws {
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
    while true {
        try Task.checkCancellation()
        if offset == fileSize {
            // A clean end without the zero blocks is accepted, as Go's reader does.
            guard pax.isEmpty, longName == nil, longLink == nil else { throw invalid("tar metadata without an entry") }
            return summary
        }
        let header = try block()
        if header.allSatisfy({ $0 == 0 }) {
            guard pax.isEmpty, longName == nil, longLink == nil else { throw invalid("tar metadata without an entry") }
            // One zero block needs a second, or the end of the file.
            if offset < fileSize, !(try block()).allSatisfy({ $0 == 0 }) { throw invalid("invalid tar end marker") }
            return summary
        }
        guard tarChecksumMatches(header) else { throw invalid("invalid tar checksum") }
        let magic = [UInt8](header[257..<265])
        let posix = magic == Array("ustar\0".utf8) + Array("00".utf8)
        let gnu = magic == Array("ustar  \0".utf8)
        guard posix || gnu else { throw invalid("unsupported tar header; expected ustar, pax or GNU format") }
        var size = try archiveHeaderNumber(header, 124..<136, allowBase256: true)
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
            continue
        case 76, 75:  // GNU long name, long link target
            guard gnu else { throw invalid("GNU long name in a non-GNU tar header") }
            let name = try text(Data(try body(size, limit: 4097).prefix { $0 != 0 }), "long name")
            if type == 76 {
                guard longName == nil else { throw invalid("consecutive GNU long names") }
                longName = name
            } else {
                guard longLink == nil else { throw invalid("consecutive GNU long links") }
                longLink = name
            }
            continue
        case 103: throw unsupported("global PAX archive metadata")
        default: break
        }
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
            continue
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
