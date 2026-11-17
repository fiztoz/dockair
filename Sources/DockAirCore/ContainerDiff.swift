import Foundation

let containerDiffMaximumBytes = 8 * 1024 * 1024
let containerDiffMaximumEntries = 100000
let containerDiffHelperImage = "docker.io/library/python:3.12-alpine"

extension Gateway {
    func containerChanges(_ request: Request, ref: String) async throws -> Response {
        guard request.query.isEmpty else { throw unsupported("filesystem diff query options") }
        try Task.checkCancellation()
        let (record, native) = try await lookup(ref)
        guard let native else { throw missing("native container", ref) }
        try validateContainerDiffTarget(record, native: native)
        let excluded = try containerDiffExclusions(record, native: native)
        let runtime = runtime
        let directory = store.directory
        // Cooperative only: native RPCs are drained before releasing ownership or staging files.
        let changes = try await withTimeout(.seconds(180)) {
            try await runtime.containerChanges(record, excluding: excluded, directory: directory)
        }
        try Task.checkCancellation()
        return try Response(json: validatedContainerChanges(changes, excluding: excluded))
    }
}

func validateContainerDiffTarget(_ record: ContainerRecord, native: JSON, before: JSON? = nil) throws {
    guard native["configuration"]["labels"]["io.dockair.id"].string == record.id else {
        throw conflict("diff container ownership changed")
    }
    guard ["running", "stopped"].contains(native["status"]["state"].string), !record.restartPending else {
        throw conflict("diff requires a running or stopped container without a pending restart")
    }
    if let before {
        guard native["configuration"] == before["configuration"],
            native["status"]["state"] == before["status"]["state"],
            native["status"]["startedDate"] == before["status"]["startedDate"]
        else { throw conflict("native container changed during filesystem diff") }
    }
}

/// Exclude actual mounts, not their host sources. No target data is ever mounted on macOS.
func containerDiffExclusions(_ record: ContainerRecord, native: JSON) throws -> [String] {
    let targets =
        ["/dev", "/proc", "/sys", "/etc/hosts", "/etc/hostname", "/etc/resolv.conf"]
        + record.mounts.map(\.destination)
        + Array(record.config["HostConfig"]["Tmpfs"].object.keys)
        + native["configuration"]["mounts"].array.map { $0["destination"].string }
    var result: [String] = []
    var seen: Set<Data> = []
    for target in targets {
        let parts = target.split(separator: "/")
        guard target.hasPrefix("/"), !target.utf8.contains(0), !parts.isEmpty,
            parts.allSatisfy({ $0 != "." && $0 != ".." })
        else { throw unsupported("filesystem diff with an unresolvable or root mount destination") }
        let path = "/" + parts.joined(separator: "/")
        guard path.utf8.count <= 4096 else { throw unsupported("filesystem diff mount destination length") }
        // Swift String equality folds canonically equivalent Unicode; Linux filenames do not.
        if seen.insert(Data(path.utf8)).inserted { result.append(path) }
    }
    guard result.count <= 256, try JSON.strings(result).data().count <= 65536 else {
        throw unsupported("filesystem diff with more than 256 mounts or oversized mount destinations")
    }
    return result
}

func diffPathIsExcluded(_ path: String, excluding: [String]) -> Bool {
    let bytes = Data(path.utf8)
    return excluding.contains { value in
        let prefix = Data(value.utf8)
        return bytes == prefix || bytes.starts(with: prefix + Data([47]))
    }
}

/// The runtime/inspector is an adapter, not authority to send malformed or out-of-scope paths.
func validatedContainerChanges(_ changes: [JSON], excluding: [String]) throws -> JSON {
    guard changes.count <= containerDiffMaximumEntries else { throw APIError(502, "too many filesystem changes") }
    var paths: Set<Data> = []
    var result: [JSON] = []
    for change in changes {
        guard case .object(let fields) = change, Set(fields.keys) == ["Path", "Kind"],
            case .string(let path) = change["Path"], path.hasPrefix("/"), path != "/",
            path.utf8.count <= 4096, !path.utf8.contains(0),
            path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
            case .integer(let kind) = change["Kind"], (0...2).contains(kind),
            paths.insert(Data(path.utf8)).inserted, !diffPathIsExcluded(path, excluding: excluding)
        else { throw APIError(502, "invalid filesystem change returned by the runtime") }
        result.append(change)
    }
    result.sort { $0["Path"].string.utf8.lexicographicallyPrecedes($1["Path"].string.utf8) }
    let value = JSON.array(result)
    guard try value.data().count <= containerDiffMaximumBytes else {
        throw APIError(502, "filesystem changes exceed 8 MiB")
    }
    return value
}
