import Darwin
import Foundation
import Synchronization

/// Owns staging files even when an HTTP client abandons its response handshake.
final class ArchiveWorkspace: Sendable {
    let directory: String
    init(parent: String) throws {
        directory = parent + "/archive-" + newID()
        try privateDirectory(directory)
    }
    deinit {
        // Uploaded directory modes may otherwise prevent cleanup by the host user.
        if let entries = FileManager.default.enumerator(atPath: directory) {
            while let path = entries.nextObject() as? String {
                var info = stat()
                let target = directory + "/" + path
                if lstat(target, &info) == 0, info.st_mode & S_IFMT == S_IFDIR { chmod(target, 0o700) }
            }
        }
        try? FileManager.default.removeItem(atPath: directory)
    }
}

extension Gateway {
    func containerArchive(_ request: Request, ref: String) async throws -> Response {
        let allowed: Set<String> = request.method == "PUT" ? ["path", "noOverwriteDirNonDir", "copyUIDGID"] : ["path"]
        for key in request.query.keys where !allowed.contains(key) { throw unsupported("archive option \(key)") }
        let path = try containerArchivePath(request.value("path"))
        let copyOwnership = try archiveFlag(request, "copyUIDGID")
        _ = try archiveFlag(request, "noOverwriteDirNonDir")
        let (record, native) = try await lookup(ref)
        guard let native else { throw missing("native container", ref) }
        guard native["configuration"]["labels"]["io.dockair.id"].string == record.id else {
            throw conflict("archive container ownership changed")
        }
        let stopped = native["status"]["state"].string == "stopped"
        guard stopped || native["status"]["state"].string == "running" else {
            throw conflict("archive transfer requires a running or stopped container")
        }
        if stopped {
            if request.method == "PUT", record.config["HostConfig"]["ReadonlyRootfs"].bool {
                throw conflict("archive destination has a read-only root filesystem")
            }
            try verifyStoppedArchiveOwner(record, native: native)
            try validateStoppedArchivePath(path, record: record, recursive: request.method == "GET")
        }
        let runtime = runtime
        let directory = store.directory
        return try await withTimeout(.seconds(300)) {
            let session =
                stopped
                ? try await runtime.stoppedArchive(record, directory: directory, writable: request.method == "PUT")
                : nil
            let result: Result<Response, any Error>
            do {
                // Resolve in the workload root, never in the gateway or helper
                // account database, and before anything reaches the guest tar.
                let ownership = try await archiveOwnershipPlan(
                    copyOwnership: copyOwnership, method: request.method, record: record, runtime: runtime,
                    name: session?.containerName ?? record.runtimeName, root: session?.root ?? "")
                result = .success(
                    try await transferArchive(
                        request, path: path, runtime: runtime, name: session?.containerName ?? record.runtimeName,
                        root: session?.root ?? "", directory: directory, stoppedRecord: stopped ? record : nil,
                        ownership: ownership))
            } catch { result = .failure(error) }
            if let session {
                // Cancellation cannot bypass helper shutdown or release the
                // mutation gate while it still has the cloned disk mounted.
                do { try await Task.detached { try await session.close() }.value } catch {
                    throw APIError(500, "Archive helper cleanup failed; upload was not committed: \(error)")
                }
            }
            let response = try result.get()
            try Task.checkCancellation()
            if request.method == "PUT", let session { try await session.commit() }
            return response
        }
    }
}

private func transferArchive(
    _ request: Request, path: String, runtime: any ContainerRuntime, name: String, root: String,
    directory: String, stoppedRecord: ContainerRecord?, ownership: ArchiveOwnership? = nil
) async throws -> Response {
    let guestPath = root + (path == "/" && !root.isEmpty ? "/." : path)
    let data = try await archiveCommand(
        runtime, name: name, script: archiveStatScript, operation: "stat", arguments: [guestPath])
    let info = try dockerArchiveStat(data, path: path)
    let headers = ["X-Docker-Container-Path-Stat": try info.data().base64EncodedString()]
    if request.method == "HEAD" { return Response(200, headers: headers) }
    let workspace = try ArchiveWorkspace(parent: directory)
    let archive = workspace.directory + "/payload.tar"
    if request.method == "GET" {
        FileManager.default.createFile(atPath: archive, contents: nil, attributes: [.posixPermissions: 0o600])
        let writer = try FileHandle(forWritingTo: URL(fileURLWithPath: archive))
        defer { try? writer.close() }
        _ = try await archiveCommand(
            runtime, name: name, script: archiveExportScript, operation: "export", arguments: [guestPath],
            stdout: writer)
        try writer.close()
        let reader = try FileHandle(forReadingFrom: URL(fileURLWithPath: archive))
        return Response(contentType: "application/x-tar", headers: headers) { output in
            // Capturing both owners also covers responses whose stream never starts.
            defer {
                withExtendedLifetime(workspace) {}
                try? reader.close()
            }
            try await pump(reader) { try await output.write($0) }
        }
    }
    guard info["mode"].int & (1 << 31) != 0 else { throw invalid("archive destination must be a directory") }
    let context = workspace.directory + "/contents"
    try privateDirectory(context)
    let extraction = Task.detached {
        let staged = try extractBuild(
            request.body, to: context, preserveMetadata: true, collectOwnership: ownership != nil)
        return (try archiveManifest(context, omitting: staged.impliedDirectories), staged)
    }
    let extracted = try await withTaskCancellationHandler {
        try await extraction.value
    } onCancel: {
        extraction.cancel()
    }
    let manifest = extracted.0
    let staged = extracted.1
    if let record = stoppedRecord {
        for relative in manifest.paths.split(separator: 0) {
            let entry = String(decoding: relative, as: UTF8.self)
            try validateStoppedArchivePath(path + "/" + entry, record: record, recursive: true)
        }
    }
    let manifestPath = workspace.directory + "/manifest"
    try manifest.checks.write(to: URL(fileURLWithPath: manifestPath))
    let pathsPath = workspace.directory + "/paths"
    try manifest.paths.write(to: URL(fileURLWithPath: pathsPath))
    // Repack validated files so unknown PAX metadata never reaches a guest tar implementation.
    // With copyUIDGID the repack is an intermediate: its host ownership fields are
    // rewritten from the client archive or the resolved container account below.
    let repacked = workspace.directory + (ownership == nil ? "/payload.tar" : "/repacked.tar")
    _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(
        [
            "--format=pax", "--no-xattrs", "--no-acls", "--no-fflags", "--no-mac-metadata",
            "-cf", repacked, "-C", context, "--no-recursion", "--null", "-T", pathsPath,
        ], timeout: .seconds(300))
    if let ownership {
        let owners = staged.owners
        let rewrite = Task.detached {
            try rewriteArchiveOwnership(from: repacked, to: archive, ownership: ownership, owners: owners)
        }
        try await withTaskCancellationHandler {
            try await rewrite.value
        } onCancel: {
            rewrite.cancel()
        }
    }
    let size = try FileManager.default.attributesOfItem(atPath: archive)[.size] as? NSNumber
    guard let size, size.intValue <= maxBuildBytes else { throw APIError(413, "archive exceeds 512 MiB") }
    let preflight = try FileHandle(forReadingFrom: URL(fileURLWithPath: manifestPath))
    defer { try? preflight.close() }
    let method = try await archiveCommand(
        runtime, name: name, script: archivePreflightScript, operation: "preflight",
        arguments: [guestPath, try archiveFlag(request, "noOverwriteDirNonDir") ? "1" : "0"], stdin: preflight)
    if method == Data("entries\n".utf8) {
        // No tar in the image (UBI-minimal ones, for example): one exec per staged entry.
        // The manifest lists each directory before its contents.
        guard ownership == nil else { throw unsupported("archive ownership copies without tar in the image") }
        for line in manifest.checks.split(separator: UInt8(ascii: "\n")) {
            try Task.checkCancellation()
            let entry = String(decoding: line, as: UTF8.self)
            let relative = String(entry.dropFirst(2))
            let staged = context + "/" + relative.dropFirst(2)
            var info = stat()
            guard lstat(staged, &info) == 0 else { throw invalid("cannot read archive entry") }
            let file = entry.hasPrefix("f:")
            let input = file ? try FileHandle(forReadingFrom: URL(fileURLWithPath: staged)) : nil
            defer { try? input?.close() }
            _ = try await archiveCommand(
                runtime, name: name, script: archiveEntryImportScript, operation: "entry",
                arguments: [
                    guestPath, file ? "f" : "d", relative, String(info.st_mode & 0o7777, radix: 8),
                    String(info.st_mtimespec.tv_sec),
                ], stdin: input)
        }
        withExtendedLifetime(workspace) {}
        return Response(200)
    }
    let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: archive))
    defer { try? input.close() }
    _ = try await archiveCommand(
        runtime, name: name, script: ownership == nil ? archiveImportScript : archiveOwnershipImportScript,
        operation: "import", arguments: [guestPath], stdin: input)
    withExtendedLifetime(workspace) {}
    return Response(200)
}

func archiveFlag(_ request: Request, _ key: String) throws -> Bool {
    let value = request.value(key).lowercased()
    guard ["", "0", "1", "false", "true"].contains(value) else { throw invalid("invalid archive boolean \(key)") }
    return value == "1" || value == "true"
}

/// Resolves `copyUIDGID` against the workload's own account database.
///
/// A running container exposes its root at `/`; a stopped container is served by
/// a helper that mounts the target disk under `root`. Both cases read the same
/// `etc/passwd` and `etc/group` files, never the host's.
func archiveOwnershipPlan(
    copyOwnership: Bool, method: String, record: ContainerRecord, runtime: any ContainerRuntime,
    name: String, root: String
) async throws -> ArchiveOwnership? {
    guard copyOwnership, method == "PUT" else { return nil }
    let user = record.config["User"].string
    guard !user.isEmpty else { return .perEntry }
    guard user.utf8.count <= 256 else { throw invalid("invalid container user for archive ownership") }
    let directory = root.isEmpty ? "/" : root
    guard directory.hasPrefix("/") else { throw conflict("archive target root is not absolute") }
    let data = try await archiveCommand(
        runtime, name: name, script: archiveIdentitiesScript, operation: "identities", arguments: [directory])
    let parts = data.split(separator: 0, omittingEmptySubsequences: false)
    guard parts.count == 2 else { throw APIError(502, "invalid guest archive identity response") }
    let identities = ArchiveIdentityTable(
        passwd: String(decoding: parts[0], as: UTF8.self), group: String(decoding: parts[1], as: UTF8.self))
    return .fixed(try identities.owner(for: user))
}

func containerArchivePath(_ path: String) throws -> String {
    guard !path.isEmpty, !path.contains("\0"), path.utf8.count <= 4096 else { throw invalid("invalid archive path") }
    let absolute = path.hasPrefix("/") ? path : "/" + path
    guard !absolute.split(separator: "/").contains("..") else { throw invalid("archive path contains '..'") }
    // Keep the trailing slash and '/.' spelling: docker cp uses them to request directory contents.
    return absolute
}

/// Go's os.FileMode uses different type bits from POSIX st_mode.
func dockerArchiveStat(_ data: Data, path: String) throws -> JSON {
    let fields = String(decoding: data, as: UTF8.self).split(separator: "\n")
    guard fields.count == 3, let mode = UInt32(fields[0], radix: 16),
        let size = Int64(fields[1]), size >= 0, let seconds = Int64(fields[2])
    else { throw APIError(502, "invalid guest archive stat response") }
    let type = mode & 0o170000
    guard type == 0o100000 || type == 0o040000 else {
        throw unsupported("archive source must be a regular file or directory")
    }
    var dockerMode = mode & 0o777
    if type == 0o040000 { dockerMode |= 1 << 31 }
    if mode & 0o4000 != 0 { dockerMode |= 1 << 23 }
    if mode & 0o2000 != 0 { dockerMode |= 1 << 22 }
    if mode & 0o1000 != 0 { dockerMode |= 1 << 20 }
    return [
        "name": .string(URL(fileURLWithPath: path).lastPathComponent), "size": .integer(size),
        "mode": .integer(Int64(dockerMode)),
        "mtime": .string(Date(timeIntervalSince1970: Double(seconds)).ISO8601Format()), "linkTarget": "",
    ]
}

func archiveStat(_ runtime: any ContainerRuntime, name: String, path: String) async throws -> JSON {
    let data = try await archiveCommand(
        runtime, name: name, script: archiveStatScript, operation: "stat", arguments: [path])
    return try dockerArchiveStat(data, path: path)
}

func archiveCommand(
    _ runtime: any ContainerRuntime, name: String, script: String, operation: String, arguments: [String],
    stdin: FileHandle? = nil, stdout: FileHandle? = nil
) async throws -> Data {
    let captured = Mutex((data: Data(), error: Data(), bytes: 0))
    let code = try await archiveExecute(
        runtime,
        name,
        request: [
            "Cmd": .strings(["/bin/sh", "-c", script, "dockair-archive-" + operation] + arguments),
            "User": "0:0", "WorkingDir": "/", "Env": ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL=C"],
            "AttachStdout": true, "AttachStderr": true, "OpenStdin": .bool(stdin != nil), "Tty": false,
        ], stdin: stdin,
        output: { stream, chunk in
            try captured.withLock { value in
                if stream == 1 {
                    let limit = stdout == nil ? 1 << 20 : maxBuildBytes
                    guard chunk.count <= limit - value.bytes else {
                        throw APIError(413, "archive output exceeds byte limit")
                    }
                    value.bytes += chunk.count
                    if let stdout { try stdout.write(contentsOf: chunk) } else { value.data.append(chunk) }
                } else {
                    value.error.append(chunk.prefix(max(0, 16384 - value.error.count)))
                }
            }
        })
    try Task.checkCancellation()
    guard code == 0 else {
        let message = captured.withLock { String(decoding: $0.error, as: UTF8.self) }
        switch code {
        case 40: throw conflict("archive would replace a directory with a file or a file with a directory")
        case 44: throw missing("container path", arguments.first ?? "")
        case 45: throw unsupported("archive symlinks and special files")
        case 46:
            throw unsupported(
                "archive transfer requires /bin/sh and GNU or BusyBox stat in the image, plus find and tar to"
                    + " download, or tar or cat, mkdir and chmod to upload")
        case 47: throw APIError(500, "container account database could not be read; archive ownership was not applied")
        default: throw APIError(500, "guest archive \(operation) failed (\(code)): \(message)")
        }
    }
    return captured.withLock { $0.data }
}

/// Apple's FileHandle readiness stream delivers regular-file bytes but no EOF.
/// Feed staged files through the same cancellable pipe used by interactive exec.
func archiveExecute(
    _ runtime: any ContainerRuntime, _ name: String, request: JSON, stdin: FileHandle?,
    output: @escaping @Sendable (UInt8, Data) async throws -> Void
) async throws -> Int32 {
    let console = try ConsoleSession(openStdin: stdin != nil)
    let reader = await console.stdin
    return try await withThrowingTaskGroup(of: Int32?.self) { group in
        group.addTask {
            try await runtime.execute(
                name, request: request, stdin: reader,
                started: { await console.connected($0) }, output: output)
        }
        if let stdin {
            group.addTask {
                try await pump(stdin) { try await console.write($0) }
                await console.closeInput()
                return nil
            }
        }
        do {
            while let result = try await group.next() {
                if let code = result {
                    group.cancelAll()
                    await console.finish()
                    return code
                }
            }
            throw APIError(502, "archive process returned no exit status")
        } catch {
            group.cancelAll()
            await console.finish()
            throw error
        }
    }
}

/// Paths are passed as data, never interpolated into a shell program.
let archiveStatScript = #"""
    command -v stat >/dev/null || exit 46
    p=${1%/}; [ -n "$p" ] || p=/
    while [ "$p" != / ] && [ "$p" != . ]; do
        [ ! -L "$p" ] || exit 45
        p=${p%/*}; [ -n "$p" ] || p=/
    done
    [ -e "$1" ] || exit 44
    [ -f "$1" ] || [ -d "$1" ] || exit 45
    stat -c '%f
    %s
    %Y' -- "$1"
    """#

let archiveExportScript = #"""
    command -v find >/dev/null && command -v tar >/dev/null || exit 46
    bad=$(find "$1" ! -type f ! -type d -print -quit) || exit 1
    [ -z "$bad" ] || exit 45
    p=${1%/}; [ -n "$p" ] || p=/
    if [ "$p" = / ]; then
        exec tar -cf - -C / .
    fi
    parent=${p%/*}; [ -n "$parent" ] || parent=/
    base=${p##*/}
    exec tar -cf - -C "$parent" -- "$base"
    """#

let archivePreflightScript = #"""
    cd "$1" || exit 1
    while IFS= read -r entry; do
        type=${entry%%:*}; path=${entry#*:}
        p=$path
        while [ "$p" != . ]; do
            [ ! -L "$p" ] || exit 45
            case "$p" in */*) p=${p%/*} ;; *) p=. ;; esac
        done
        if [ "$2" = 1 ] && [ -e "$path" ]; then
            if [ "$type" = d ]; then [ -d "$path" ] || exit 40
            else [ ! -d "$path" ] || exit 40; fi
        fi
    done
    command -v tar >/dev/null && exit 0
    command -v cat >/dev/null && command -v mkdir >/dev/null && command -v chmod >/dev/null || exit 46
    printf 'entries\n'
    """#

/// Writes one staged entry, for images without tar. Missing parents get mkdir's
/// default mode, as Moby's `createImpliedDirectories` uses 0755. The mtime is kept
/// when the image's touch accepts `-d @SECONDS`.
let archiveEntryImportScript = #"""
    cd "$1" || exit 1
    case $3 in */*) mkdir -p "${3%/*}" || exit 1 ;; esac
    if [ "$2" = d ]; then
        mkdir -p "$3" || exit 1
    else
        cat > "$3" || exit 1
    fi
    chmod "$4" "$3" || exit 1
    touch -m -d "@$5" "$3" 2>/dev/null || :
    """#

let archiveImportScript = #"""
    cd "$1" || exit 1
    exec tar -xpf - --no-same-owner
    """#

/// `copyUIDGID`: every header carries a numeric owner and no account names, so
/// running as root makes tar restore exactly those IDs (Moby's `--same-owner`).
let archiveOwnershipImportScript = #"""
    cd "$1" || exit 1
    exec tar -xpf -
    """#

/// Reads the target root's own account database. The helper mounts a stopped
/// container's disk under `$1`, so the same script serves both states.
///
/// Exit 45 refuses any symlink on the way to `passwd`/`group`, including the
/// target root and its `etc`: a stopped target must never resolve its accounts
/// through a link that falls back into the helper image. Exit 47 reports a
/// database that exists but cannot be read, which is different from an absent
/// one: without an account database a numeric `Config.User` still resolves
/// (Moby allows that), but a broken one must fail before any import.
let archiveIdentitiesScript = #"""
    command -v cat >/dev/null || exit 46
    root=$1
    [ -n "$root" ] || root=/
    case $root in /*) ;; *) exit 1 ;; esac
    # An empty prefix means the root itself, so "$path/etc" stays absolute.
    path=${root%/}
    [ ! -L "${path:-/}" ] || exit 45
    [ -d "${path:-/}" ] || exit 47
    etc=$path/etc
    [ ! -L "$etc" ] || exit 45
    [ ! -e "$etc" ] || [ -d "$etc" ] || exit 47
    for name in passwd group; do
        file=$etc/$name
        [ ! -L "$file" ] || exit 45
        [ ! -e "$file" ] || [ -f "$file" ] || exit 45
    done
    for name in passwd group; do
        file=$etc/$name
        [ "$name" = passwd ] || printf '\0'
        if [ -e "$file" ]; then
            cat -- "$file" || exit 47
        fi
    done
    """#

/// Emits the staged paths the guest must extract. Directories the host staging
/// invented are omitted: they carry no client metadata, and a header for one
/// would rewrite an existing destination parent. A missing parent is created by
/// the guest tar, matching Moby's `createImpliedDirectories`.
func archiveManifest(_ directory: String, omitting implied: Set<String> = []) throws
    -> (checks: Data, paths: Data)
{
    guard let entries = FileManager.default.enumerator(atPath: directory) else { throw invalid("cannot read archive") }
    var manifest = Data()
    var paths = Data()
    while let path = entries.nextObject() as? String {
        try Task.checkCancellation()
        guard !path.contains("\n"), !path.contains("\r") else {
            throw unsupported("archive filenames containing newlines")
        }
        var info = stat()
        guard lstat(directory + "/" + path, &info) == 0 else { throw invalid("cannot read archive entry") }
        let type = info.st_mode & S_IFMT
        guard type == S_IFREG || type == S_IFDIR else { throw unsupported("archive links and special files") }
        guard access(directory + "/" + path, type == S_IFDIR ? R_OK | X_OK : R_OK) == 0 else {
            throw unsupported("archive permissions that prevent the gateway user from reading staged files")
        }
        // Descendants still ship; only the invented directory itself is skipped.
        if type == S_IFDIR, implied.contains(path) { continue }
        manifest.append(Data(((type == S_IFDIR ? "d:" : "f:") + "./" + path + "\n").utf8))
        paths.append(Data(("./" + path + "\0").utf8))
    }
    return (manifest, paths)
}
