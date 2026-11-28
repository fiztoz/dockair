import Darwin
import Foundation

private func watchIOError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

/// Path components are passed as data. Empty relative paths name the watched root itself.
private func watchParts(_ path: String, absolute: Bool) throws -> [String] {
    guard path.hasPrefix("/") == absolute, !path.contains("\0") else { throw invalid("invalid Compose Watch path") }
    if path == (absolute ? "/" : "") { return [] }
    let suffix = absolute ? path.dropFirst() : path[...]
    let parts = suffix.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
        throw invalid("invalid Compose Watch path")
    }
    return parts.map(String.init)
}

/// Each lookup is relative to a pinned parent descriptor, including intermediate directories.
private func watchOpen(_ parent: FileHandle, parts: [String]) throws -> FileHandle {
    var current = parent
    for (index, part) in parts.enumerated() {
        var before = stat()
        guard fstatat(current.fileDescriptor, part, &before, AT_SYMLINK_NOFOLLOW) == 0 else { throw watchIOError() }
        let kind = before.st_mode & S_IFMT
        guard kind == S_IFDIR || (kind == S_IFREG && index + 1 == parts.count) else {
            throw invalid("Compose Watch source contains a symlink or unsupported entry: \(part)")
        }
        let fd = openat(
            current.fileDescriptor, part,
            O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (kind == S_IFDIR ? O_DIRECTORY : 0))
        guard fd >= 0 else { throw watchIOError() }
        let value = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var after = stat()
        guard fstat(fd, &after) == 0, before.st_dev == after.st_dev, before.st_ino == after.st_ino,
            after.st_mode & S_IFMT == kind
        else { throw POSIXError(.EAGAIN) }
        current = value
    }
    return current
}

func composeWatchOpenSource(_ path: String) throws -> FileHandle {
    var parts = try watchParts(path, absolute: true)
    // macOS exposes these standard directories through fixed symlinks into /private.
    if let first = parts.first, first == "tmp" || first == "var" || first == "etc" { parts.insert("private", at: 0) }
    let fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { throw watchIOError() }
    return try watchOpen(FileHandle(fileDescriptor: fd, closeOnDealloc: true), parts: parts)
}

/// Stage regular payloads under private, numeric names. No source or destination path becomes shell code or a tar member name.
struct ComposeWatchSyncBatch {
    let workspace: ArchiveWorkspace
    let archive: String

    static func prepare(
        source: String, target: String, changed: [String], removedFiles: [String], removedDirectories: [String],
        matches: (String, Bool) -> Bool
    ) async throws -> Self? {
        let base = try watchParts(target, absolute: true)
        // Validate even excluded paths before allowing any filesystem operation.
        func selected(_ paths: [String], isDirectory: Bool? = nil) throws -> [[String]] {
            try paths.compactMap { path in
                let parts = try watchParts(path, absolute: false)
                let included = isDirectory.map { matches(path, $0) } ?? (matches(path, false) || matches(path, true))
                return included ? parts : nil
            }
        }
        let files = try selected(removedFiles, isDirectory: false)
        let directories = try selected(removedDirectories, isDirectory: true)
        let updates = try selected(changed)
        guard !files.isEmpty || !directories.isEmpty || !updates.isEmpty else { return nil }
        let workspace = try ArchiveWorkspace(parent: NSTemporaryDirectory())
        let staging = workspace.directory + "/entries"
        try privateDirectory(staging)
        var plan = ""
        var index = 0
        func entry(_ operation: String, _ parts: [String], mode: mode_t = 0) throws -> String {
            let guest = "/" + (base + parts).joined(separator: "/")
            guard guest != "/" || operation == "mkdir" || operation == "rmdir" else {
                throw invalid("cannot replace the guest root")
            }
            let number = String(index)
            index += 1
            try Data(guest.utf8).write(to: URL(fileURLWithPath: staging + "/p" + number))
            plan += number + " " + operation + " " + String(mode & 0o777, radix: 8) + "\n"
            return staging + "/d" + number
        }
        for parts in files { _ = try entry("remove", parts) }
        for parts in directories.sorted(by: { $0.count > $1.count }) { _ = try entry("rmdir", parts) }
        if !updates.isEmpty {
            let root = try composeWatchOpenSource(source)
            for parts in updates.sorted(by: { $0.count < $1.count }) {
                try Task.checkCancellation()
                let item = try watchOpen(root, parts: parts)
                var info = stat()
                guard fstat(item.fileDescriptor, &info) == 0 else { throw watchIOError() }
                let directory = info.st_mode & S_IFMT == S_IFDIR
                guard matches(parts.joined(separator: "/"), directory) else { continue }
                if directory {
                    _ = try entry("mkdir", parts)
                    continue
                }
                let dest = try entry("put", parts, mode: info.st_mode)
                let fd = open(dest, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw watchIOError() }
                defer { close(fd) }
                guard fcopyfile(item.fileDescriptor, fd, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
                    throw watchIOError()
                }
                var after = stat()
                guard fstat(item.fileDescriptor, &after) == 0, after.st_size == info.st_size,
                    after.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
                    after.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec
                else { throw POSIXError(.EAGAIN) }
            }
        }
        guard !plan.isEmpty else { return nil }
        try Data(plan.utf8).write(to: URL(fileURLWithPath: staging + "/plan"))
        let archive = workspace.directory + "/batch.tar"
        _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(
            [
                "--format=ustar", "--no-xattrs", "--no-acls", "--no-fflags", "--no-mac-metadata", "-cf", archive, "-C",
                staging, ".",
            ], timeout: .seconds(300))
        return Self(workspace: workspace, archive: archive)
    }
}

// A single stock exec per batch generates native guest file events and runs as Config.User. Each parent is entered
// physically and its path checked before use. Nonempty directories may contain ignored or guest-only entries.
let composeWatchGuestScript = #"""
    set -eu
    export CDPATH=
    bundle=$(mktemp -d /tmp/dockair-watch.XXXXXXXX)
    slot=
    cleanup() { if [ -n "$slot" ]; then rm -rf "$slot"; fi; rm -rf "$bundle"; }
    trap cleanup 0
    trap 'exit 1' HUP INT TERM
    tar -xf - -C "$bundle" --no-same-owner
    while IFS=' ' read -r i op mode; do
        path=$(cat "$bundle/p$i"; printf .)
        path=${path%.}
        [ "$path" != / ] || continue
        cd -P /
        rest=${path#/}
        prefix=
        missing=0
        while [ "${rest#*/}" != "$rest" ]; do
            part=${rest%%/*}
            rest=${rest#*/}
            prefix=$prefix/$part
            [ ! -L "./$part" ] || { echo 'watch parent is a symlink' >&2; exit 1; }
            if [ ! -d "./$part" ]; then
                case "$op" in remove|rmdir) missing=1; break;; esac
                mkdir "./$part"
            fi
            cd -P "./$part"
            [ "$PWD" = "$prefix" ] || { echo 'watch parent changed' >&2; exit 1; }
        done
        [ "$missing" = 0 ] || continue
        leaf=./$rest
        [ ! -L "$leaf" ] || { echo 'watch destination is a symlink' >&2; exit 1; }
        case "$op" in
            remove) if [ -f "$leaf" ]; then rm -f "$leaf"; fi;;
            rmdir) if [ -d "$leaf" ]; then
                if ! rmdir "$leaf" 2>/dev/null; then
                    [ -r "$leaf" ] && [ -x "$leaf" ] || exit 1
                    for child in "$leaf"/* "$leaf"/.[!.]* "$leaf"/..?*; do
                        if [ -e "$child" ] || [ -L "$child" ]; then continue 2; fi
                    done
                    exit 1
                fi
            fi;;
            mkdir) if [ ! -d "$leaf" ]; then mkdir "$leaf"; fi;;
            put)
                [ ! -e "$leaf" ] || [ -f "$leaf" ] || { echo 'watch destination is not a regular file' >&2; exit 1; }
                slot=$(mktemp -d ./.dockair-watch.XXXXXXXX)
                cp "$bundle/d$i" "$slot/$rest"
                chmod "$mode" "$slot/$rest"
                mv -f "$slot/$rest" .
                rmdir "$slot"
                slot=
                ;;
        esac
    done < "$bundle/plan"
    """#

func syncComposeWatch(
    socket: String, containerID: String, rule: ComposeWatchRule, changed: [String],
    removedFiles: [String], removedDirectories: [String]
) async throws {
    guard containerID.count == 64 && containerID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else {
        throw invalid("Compose Watch requires a full container ID")
    }
    guard let target = rule.target else { throw invalid("Compose Watch sync requires a guest target") }
    guard
        let batch = try await ComposeWatchSyncBatch.prepare(
            source: rule.path, target: target, changed: changed,
            removedFiles: removedFiles, removedDirectories: removedDirectories,
            matches: { rule.matches(relativePath: $0, isDirectory: $1) })
    else { return }
    let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: batch.archive))
    defer {
        try? input.close()
        withExtendedLifetime(batch) {}
    }
    _ = try await ProcessRunner(binary: "docker", environment: ProcessInfo.processInfo.environment).checked(
        [
            "--host", "unix://" + socket, "exec", "-i", containerID, "sh", "-c", composeWatchGuestScript,
        ], timeout: .seconds(300), stdin: input)
}
