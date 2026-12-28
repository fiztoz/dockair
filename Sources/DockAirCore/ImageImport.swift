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
            let rootfs: JSON = ["type": "layers", "diff_ids": [.string(layer.digest)]]
            // Moby records neither a command nor an author for an import.
            let history: JSON = ["created": .string(now), "comment": .string(message)]
            var image: JSON = [
                "created": .string(now), "architecture": .string(platform.architecture), "os": "linux",
                "config": config, "comment": .string(message), "rootfs": rootfs, "history": [history],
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
    let knownOS: Set<String> = [
        "aix", "android", "darwin", "dragonfly", "freebsd", "hurd", "illumos", "ios", "js", "linux", "nacl",
        "netbsd", "openbsd", "plan9", "solaris", "windows", "zos",
    ]
    let knownArchitectures: Set<String> = [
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
