import Darwin
import Foundation
import Synchronization
import zlib

let maxBuildBytes = 512 << 20
/// Apple's build command deletes its export directory only if it can end by itself (container 1.8.0
/// BuildOptions+LinuxBuild.swift:245). It cannot while Apple's service loads the image.
public let appleBuildGrace: Duration = .seconds(60)
/// Image archives are spooled to disk and memory-mapped, so they may exceed request buffers.
let maxImageArchiveBytes = 32 << 30
/// macOS `write(2)` fails with `EINVAL` above `INT_MAX` (2 GiB − 1), so extracted archive files
/// are written in bounded slices from the mapped archive.
let extractWriteChunkBytes = 16 << 20

extension Gateway {
    func build(_ request: Request) async throws -> Response {
        let logins = try BuildRegistryLogins(request)
        let allowed: Set<String> = [
            "dockerfile", "t", "q", "nocache", "rm", "forcerm", "pull", "buildargs", "labels", "target", "platform",
            "version",
        ]
        for key in request.query.keys where !allowed.contains(key) { throw unsupported("build option \(key)") }
        if request.value("version") == "2" {
            throw unsupported(
                "legacy builder-v2 REST builds; use docker buildx build or DOCKER_BUILDKIT=0 docker build")
        }
        let dockerfile = request.value("dockerfile").isEmpty ? "Dockerfile" : request.value("dockerfile")
        let clean = try archivePath(dockerfile)
        var arguments = ["build", "--progress", "plain"]
        var buildArguments: [String: String] = [:]
        let tags = request.query["t"] ?? []
        for tag in tags {
            try checkReference(tag)
            arguments += ["--tag", tag]
        }
        for (key, flag) in [("buildargs", "--build-arg"), ("labels", "--label")] where !request.value(key).isEmpty {
            let object = try JSON.decode(Data(request.value(key).utf8))
            guard case .object = object else { throw invalid("\(key) must be an object of strings") }
            for (key, value) in object.object.sorted(by: { $0.key < $1.key }) {
                guard case .string(let value) = value else {
                    throw unsupported("build values inherited from host environment")
                }
                arguments += [flag, key + "=" + value]
                if flag == "--build-arg" { buildArguments[key] = value }
            }
        }
        // Apple's `container build --quiet` never exits (apple/container#2387),
        // so quiet builds run normally and DockAir withholds the progress stream.
        let quiet = request.flag("q")
        if request.flag("nocache") { arguments.append("--no-cache") }
        let refresh = request.flag("pull")
        for key in ["target", "platform"] where !request.value(key).isEmpty {
            arguments += ["--" + key, request.value(key)]
        }
        // The native CLI reconciles shared builder configuration before each
        // build. Preserve it so a classic build cannot disrupt Buildx sessions.
        let builder = try await runtime.containers().first { $0["id"].string == "buildkit" }
        let settings = try classicBuildSettings(
            builder: builder, environment: buildRunner.environment ?? ProcessInfo.processInfo.environment)
        arguments += settings.arguments
        // The response owns the context, so a client that leaves before it starts cannot strand the files.
        let context = try ArchiveWorkspace(parent: store.directory + "/builds")
        let directory = context.directory
        let body = request.body
        try await Task.detached { _ = try extractBuild(body, to: directory) }.value
        let file = directory + "/" + clean
        var info = stat()
        guard lstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw invalid("Dockerfile does not exist in the build context")
        }
        var images: [BuildImage] = []
        var unread: String?
        if !logins.isEmpty, info.st_size < maxDockerfileBytes {
            let platforms = classicBuildPlatforms(request.value("platform"), environment: settings.environment)
            let target = request.value("target")
            let declared = buildArguments
            let reading = Task.detached { () throws -> [BuildImage] in
                let text = String(decoding: try Data(contentsOf: URL(fileURLWithPath: file)), as: UTF8.self)
                return try platforms.flatMap {
                    try dockerfileImages(text, arguments: declared, platform: $0, target: target)
                }
            }
            do { images = try await reading.value } catch { unread = String(describing: error) }
        }
        let pulls = try await logins.pulls(for: images, refresh: refresh, runtime: runtime)
        if refresh, pulls.isEmpty { arguments.append("--pull") }
        // Apple resolves --file against the CLI's cwd, so this must be absolute.
        arguments += ["--file", file, "--", directory]
        let command = arguments
        let runner = ProcessRunner(
            binary: buildRunner.binary, environment: settings.environment, grace: appleBuildGrace)
        let runtime = runtime
        let protectDefaultBridge = anchorDefaultNetwork
        return Response(contentType: "application/json") { [unread] output in
            defer { withExtendedLifetime(context) {} }
            let withheld = Mutex(Data())
            do {
                // The builder reports an error in the Dockerfile, but it knows nothing of DockAir's limits.
                if let unread {
                    let note = "Building without the client's registry logins: \(unread)\n"
                    if quiet {
                        withheld.withLock { $0 = Data(note.utf8) }
                    } else {
                        try await output.json(["stream": .string(note)])
                    }
                }
                for pull in pulls {
                    try await self.pullForBuild(pull, output: quiet ? nil : output)
                    // Apple's service finishes a pull even if the client has left.
                    try Task.checkCancellation()
                }
                if protectDefaultBridge {
                    // The CLI may create its default-network builder if a stopped builder cannot restart.
                    // Re-read the inventory after the context has been extracted and the stream has opened.
                    let native = try await runtime.containers()
                    if !native.contains(where: { $0["id"].string == "buildkit" && containerState($0) == "running" }) {
                        try checkDefaultBridgeAvailability(native)
                    }
                }
                let code = try await runner.stream(command) { _, data in
                    guard quiet else {
                        return try await output.json(["stream": .string(String(decoding: data, as: UTF8.self))])
                    }
                    // Keep a bounded tail so a failed quiet build still explains itself.
                    withheld.withLock {
                        $0.append(data)
                        if $0.count > 65536 { $0.removeFirst($0.count - 65536) }
                    }
                }
                guard code == 0 else {
                    let tail = withheld.withLock { String(decoding: $0, as: UTF8.self) }
                    throw CommandError(
                        code: code,
                        description: "Apple Container build exited \(code)" + (tail.isEmpty ? "" : ":\n" + tail))
                }
                if let tag = tags.first {
                    let image = try await runtime.image(tag)
                    let digest = image["configuration"]["descriptor"]["digest"]
                    try await output.json(["aux": ["ID": digest]])
                    // Moby's classic builder ends with these lines (api/server/backend/build
                    // backend.go and tag.go; build_routes.go for -q), and docker-java takes the
                    // image ID from them rather than from aux.
                    if quiet {
                        try await output.json(["stream": .string(digest.string + "\n")])
                    } else {
                        let short = digest.string.split(separator: ":").last.map { String($0.prefix(12)) } ?? ""
                        try await output.json(["stream": .string("Successfully built \(short)\n")])
                        for tag in tags {
                            let name = familiarImageName((try? canonicalImageReference(tag)) ?? tag)
                            try await output.json(["stream": .string("Successfully tagged \(name)\n")])
                        }
                    }
                    await self.emit("image", "build", digest.string)
                }
            } catch {
                try? await output.json([
                    "error": .string(String(describing: error)),
                    "errorDetail": ["message": .string(String(describing: error))],
                ])
            }
        }
    }
}

extension Gateway {
    private func pullForBuild(_ pull: BuildPull, output: HTTPOutput?) async throws {
        let source = pull.login == nil ? "Apple Container" : "the client's registry login"
        try await output?.json(["status": .string("Pulling \(pull.reference) with \(source)")])
        let pulled: JSON?
        do {
            pulled = try await transferImage(pull.reference, platform: pull.platform, credentials: pull.login) {
                try? await output?.json($0.docker)
            }
        } catch {
            let reason =
                pull.login == nil ? String(describing: error) : DockerRegistryCredentials.transferError(error)
            throw APIError(502, "could not pull \(pull.reference) with \(source): \(reason)")
        }
        // The builder looks the image up again, by the name that it uses. Never build from another one.
        let found = try await runtime.imageFoundByApple(pull.name)
        guard found.digest == pulled?["configuration"]["descriptor"]["digest"].string else {
            throw APIError(
                409,
                "Apple Container resolves \(pull.name) to a different image, \(found.reference). Remove that"
                    + " image, or give the new one another name with docker tag and use that in the Dockerfile")
        }
    }
}

/// The platforms that Apple's CLI builds for. Its `--platform` takes a list, and a request can leave them to
/// the CLI, which then reads the gateway's environment (container 1.8.0 BuildOptions+LinuxBuild.swift
/// `resolvePlatforms`).
func classicBuildPlatforms(_ requested: String, environment: [String: String]) -> [String] {
    let platforms = requested.split(separator: ",").map(String.init)
    if !platforms.isEmpty { return platforms }
    let platform = environment["CONTAINER_DEFAULT_PLATFORM"] ?? ""
    return [platform.isEmpty ? "linux/arm64" : platform]
}

func classicBuildSettings(builder: JSON?, environment: [String: String]) throws
    -> (arguments: [String], environment: [String: String])
{
    guard let builder else { return ([], environment) }
    let configuration = builder["configuration"]
    let cpus = configuration["resources"]["cpus"].int
    let memory = configuration["resources"]["memoryInBytes"].int
    guard cpus > 0, memory > 0 else { throw invalid("invalid shared builder resources") }
    var arguments = ["--cpus", String(cpus), "--memory", String(memory)]
    var environment = environment
    for key in ["NO_COLOR", "BUILDKIT_COLORS"] {
        environment.removeValue(forKey: key)
        if let value = configuration["initProcess"]["environment"].strings.first(where: { $0.hasPrefix(key + "=") }) {
            environment[key] = String(value.dropFirst(key.count + 1))
        }
    }
    if configuration["ssh"].bool {
        guard let agent = environment["SSH_AUTH_SOCK"], !agent.isEmpty else {
            throw unsupported("classic build without the existing builder's SSH agent")
        }
        arguments += ["--ssh", "default"]
    }
    return (arguments, environment)
}

func archivePath(_ name: String) throws -> String {
    guard !name.hasPrefix("/"), !name.contains("\\"), !name.contains("\0") else {
        throw invalid("archive paths must be relative")
    }
    let parts = name.split(separator: "/").filter { $0 != "." }
    guard !parts.contains("..") else { throw invalid("archive path escapes the build context") }
    return parts.joined(separator: "/")
}

/// Writes `bytes` in slices of at most `chunkSize` bytes so large entries (such as >2 GiB OCI
/// image layers) stay below macOS `write(2)`'s `INT_MAX` single-call limit without copying a
/// memory-mapped archive slice.
func writeChunked(_ bytes: Data, chunkSize: Int = extractWriteChunkBytes, write: (Data) throws -> Void) throws {
    precondition(chunkSize > 0 && chunkSize <= Int(Int32.max))
    var cursor = bytes.startIndex
    while cursor < bytes.endIndex {
        try Task.checkCancellation()
        let end = min(cursor + chunkSize, bytes.endIndex)
        try write(bytes[cursor..<end])
        cursor = end
    }
}

func writeChunked(_ bytes: Data, to handle: FileHandle, chunkSize: Int = extractWriteChunkBytes) throws {
    try writeChunked(bytes, chunkSize: chunkSize) { try handle.write(contentsOf: $0) }
}

/// A bounded tar reader. It never materializes links or special files.
///
/// With `collectOwnership` it also returns the numeric owner each entry declared,
/// keyed by the same normalized path it stages. It always reports the
/// directories it had to invent, because no tar header may describe them.
///
/// With `recordSymlinks` a symlink entry is not an error, but it is still never
/// created: its path and target text are returned in `ArchiveExtraction.symlinks`
/// for the caller to resolve inside the archive. No path under a recorded link
/// may be extracted, so nothing on disk can ever be reached through one.
@discardableResult
func extractBuild(
    _ input: Data, to directory: String, limit: Int = maxBuildBytes, preserveMetadata: Bool = false,
    collectOwnership: Bool = false, recordSymlinks: Bool = false, writeChunkSize: Int = extractWriteChunkBytes
) throws -> ArchiveExtraction {
    guard input.count <= limit else { throw invalid("build context exceeds byte limit") }
    let data = input.starts(with: [0x1f, 0x8b]) ? try gunzip(input, limit: limit) : input
    var offset = 0
    var total = 0
    var entries = 0
    var owners: [String: ArchiveOwner] = [:]
    var declared: Set<String> = []
    var synthesized: Set<String> = []
    var symlinks: [String: String] = [:]
    var pax: [String: String] = [:]
    var directories: [(String, Int, Date)] = []
    // Moby only creates a parent that the destination lacks, and never rewrites
    // an existing one (`createImpliedDirectories` in pkg/archive). So a parent
    // invented here must not become a header: the guest tar creates a missing
    // parent itself and leaves an existing one alone, exactly like Moby.
    func makeDirectory(_ target: String) throws {
        let prefix = directory + "/"
        var probe = target
        while probe.utf8.count > directory.utf8.count, !FileManager.default.fileExists(atPath: probe) {
            if probe.hasPrefix(prefix) { synthesized.insert(String(probe.dropFirst(prefix.count))) }
            probe = (probe as NSString).deletingLastPathComponent
        }
        try FileManager.default.createDirectory(
            atPath: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    }
    func extraction() throws -> ArchiveExtraction {
        // Apply directory metadata last so read-only directories can contain files.
        for (path, mode, modified) in directories.reversed() {
            try FileManager.default.setAttributes(
                [.posixPermissions: mode, .modificationDate: modified], ofItemAtPath: path)
        }
        return ArchiveExtraction(
            owners: collectOwnership ? owners : [:], impliedDirectories: synthesized.subtracting(declared),
            symlinks: symlinks)
    }
    while offset + 512 <= data.count {
        try Task.checkCancellation()
        let header = data.subdata(in: offset..<offset + 512)
        offset += 512
        if header.allSatisfy({ $0 == 0 }) { return try extraction() }
        entries += 1
        guard entries <= 100_000 else { throw invalid("build context exceeds entry limit") }
        func string(_ range: Range<Int>) throws -> String {
            let bytes = header[range].prefix { $0 != 0 }
            guard let value = String(data: Data(bytes), encoding: .utf8) else {
                throw invalid("archive filename is not UTF-8")
            }
            return value
        }
        func octal(_ range: Range<Int>) throws -> Int {
            let text = try string(range).trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.isEmpty || text.allSatisfy({ "01234567".contains($0) }),
                let number = Int(text.isEmpty ? "0" : text, radix: 8)
            else { throw invalid("invalid tar numeric field") }
            return number
        }
        let checksum = header.enumerated().reduce(0) { $0 + ((148..<156).contains($1.offset) ? 32 : Int($1.element)) }
        guard checksum == (try octal(148..<156)) else { throw invalid("invalid tar checksum") }
        var size = try octal(124..<136)
        let type = header[156]
        if let declared = pax["size"], ![120, 103].contains(type) {
            guard let value = Int(declared), value >= 0 else { throw invalid("invalid PAX size") }
            size = value
        }
        guard size >= 0, size <= limit - total, size <= data.count - offset else {
            throw invalid("truncated or oversized build context")
        }
        let blocks = (size + 511) / 512
        guard blocks * 512 <= data.count - offset else { throw invalid("truncated tar padding") }
        // A range, not a copy: image layers can be large and the input may be memory-mapped.
        let content = offset..<offset + size
        offset += blocks * 512
        total += size
        if type == 120 {
            guard size <= 1 << 20 else { throw invalid("PAX metadata too large") }
            pax = try parsePAX(data.subdata(in: content))
            continue
        }
        if type == 103 { throw unsupported("global PAX archive metadata") }
        let prefix = try string(345..<500)
        let filename = try string(0..<100)
        // Moby joins every entry name under the destination (`filepath.Join` in pkg/archive's
        // `Unpack`), so a leading slash changes nothing. Python's tarfile keeps the slash of an
        // absolute name, which is how Testcontainers for Python names the files it copies in.
        let name = pax["path"] ?? (prefix.isEmpty ? filename : prefix + "/" + filename)
        let path = try archivePath(String(name.drop { $0 == "/" }))
        let mode = try octal(100..<108) & 0o777
        let owner: ArchiveOwner?
        if collectOwnership, !path.isEmpty {
            // USTAR numeric or base-256, overridden by local PAX uid/gid records.
            let uid = try pax["uid"].map(archivePAXID) ?? archiveHeaderNumber(header, 108..<116, allowBase256: true)
            let gid = try pax["gid"].map(archivePAXID) ?? archiveHeaderNumber(header, 116..<124, allowBase256: true)
            guard let resolved = ArchiveOwner(uid: uid, gid: gid) else {
                throw invalid("tar owner is outside the 32-bit Linux ID range")
            }
            owner = resolved
        } else {
            owner = nil
        }
        let modified: Date
        if preserveMetadata {
            let seconds = try pax["mtime"].flatMap(Double.init) ?? Double(octal(136..<148))
            guard seconds.isFinite else { throw invalid("invalid archive modification time") }
            modified = Date(timeIntervalSince1970: seconds)
        } else {
            modified = Date()
        }
        var linkTarget = ""
        if recordSymlinks, type == 50 { linkTarget = try pax["linkpath"] ?? string(157..<257) }
        pax = [:]
        if path.isEmpty {
            guard type == 53 else { throw invalid("empty archive file path") }
            continue
        }
        if let owner { owners[path] = owner }
        let target = directory + "/" + path
        if !symlinks.isEmpty {
            // Neither a second entry for a link's path nor one beneath it.
            var ancestor = path
            while true {
                guard symlinks[ancestor] == nil else { throw invalid("duplicate or invalid archive entry: \(path)") }
                guard let slash = ancestor.lastIndex(of: "/") else { break }
                ancestor = String(ancestor[..<slash])
            }
        }
        switch type {
        case 50 where recordSymlinks:
            var info = stat()
            guard lstat(target, &info) != 0 else { throw invalid("duplicate or invalid archive entry: \(path)") }
            symlinks[path] = linkTarget
        case 53:
            guard size == 0 else { throw invalid("tar directory has a body") }
            declared.insert(path)
            try makeDirectory(target)
            if preserveMetadata { directories.append((target, mode, modified)) }
        case 0, 48:
            try makeDirectory(URL(fileURLWithPath: target).deletingLastPathComponent().path)
            let fd = open(target, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, mode_t(mode))
            guard fd >= 0 else { throw invalid("duplicate or invalid archive entry: \(path)") }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try writeChunked(data[content], to: handle, chunkSize: writeChunkSize)
            try handle.close()
            if preserveMetadata {
                try FileManager.default.setAttributes(
                    [.posixPermissions: mode, .modificationDate: modified], ofItemAtPath: target)
            }
        default: throw unsupported("archive links and special files (entry type \(type))")
        }
    }
    // Go's reader, and so Moby, takes an archive that stops on an entry boundary as complete
    // (`readHeader` in archive/tar: "EOF is okay here"). Testcontainers for Python's Kafka module
    // uploads its start script before Python has written the end-of-archive blocks. A body with
    // no entry at all is still refused, although Go would read it as an empty archive.
    guard offset == data.count, entries > 0 else { throw invalid("truncated tar archive") }
    return try extraction()
}

/// What an upload staged, besides the files themselves.
struct ArchiveExtraction: Sendable {
    /// Numeric owner declared by each client entry, keyed by staged path.
    var owners: [String: ArchiveOwner] = [:]
    /// Directories that exist only because a staged path needed a parent. The
    /// client never listed them, so they carry no client metadata and must never
    /// be written as headers. See `createImpliedDirectories` in Moby
    /// v26.1.5 `pkg/archive/archive.go`.
    var impliedDirectories: Set<String> = []
    /// Symlink entries kept as text with `recordSymlinks`: staged path to target.
    var symlinks: [String: String] = [:]
}

/// Local PAX `uid`/`gid` records are decimal; anything else is malformed.
func archivePAXID(_ text: String) throws -> Int {
    guard !text.isEmpty, text.utf8.count <= 10, text.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
        let value = Int(text), (0...ArchiveOwner.maximumID).contains(value)
    else { throw invalid("invalid PAX owner") }
    return value
}

func parsePAX(_ data: Data) throws -> [String: String] {
    var offset = 0
    var values: [String: String] = [:]
    while offset < data.count {
        guard let space = data[offset...].firstIndex(of: 32),
            let length = Int(String(decoding: data[offset..<space], as: UTF8.self)),
            length > space - offset + 2, length <= data.count - offset,
            data[offset + length - 1] == 10
        else { throw invalid("invalid PAX record") }
        let entry = String(decoding: data[(space + 1)..<(offset + length - 1)], as: UTF8.self)
        let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw invalid("invalid PAX key") }
        values[String(parts[0])] = String(parts[1])
        offset += length
    }
    return values
}

func gunzip(_ input: Data, limit: Int) throws -> Data {
    var stream = z_stream()
    guard inflateInit2_(&stream, MAX_WBITS + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
        throw invalid("cannot initialize gzip decoder")
    }
    defer { inflateEnd(&stream) }
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 65536)
    try input.withUnsafeBytes { bytes in
        stream.next_in = UnsafeMutablePointer(mutating: bytes.bindMemory(to: UInt8.self).baseAddress!)
        stream.avail_in = uInt(bytes.count)
        while true {
            let status = buffer.withUnsafeMutableBytes { output in
                stream.next_out = output.bindMemory(to: UInt8.self).baseAddress!
                stream.avail_out = uInt(output.count)
                return inflate(&stream, Z_NO_FLUSH)
            }
            let count = buffer.count - Int(stream.avail_out)
            guard count <= limit - result.count else { throw invalid("expanded gzip exceeds build context limit") }
            result.append(contentsOf: buffer.prefix(count))
            if status == Z_STREAM_END {
                guard stream.avail_in == 0 else { throw invalid("trailing data after gzip archive") }
                break
            }
            guard status == Z_OK, count > 0 || stream.avail_in > 0 else {
                throw invalid("invalid or truncated gzip archive")
            }
        }
    }
    return result
}
