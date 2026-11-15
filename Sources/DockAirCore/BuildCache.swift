import Foundation
import Synchronization

/// Moby 26.1's builder-next filter fields for build-cache pruning.
private let buildCacheFields = ["id", "parent", "type", "description", "inuse", "shared", "private"]

/// Apple's builder VM owns the BuildKit cache. Its `buildctl` reports and prunes
/// records as BuildKit JSON, which maps onto Docker's `BuildCache` entries.
extension Gateway {
    /// A stopped or missing builder has no reachable cache, as in `docker system df`
    /// on a daemon without a builder, so this reports nothing rather than failing.
    func buildCacheEntries(apiMinor: Int) async throws -> [JSON] {
        guard try await buildCacheBuilderRunning() else { return [] }
        let output = try await buildCtl(["du", "--format", "{{json .}}"])
        let records = output.isEmpty ? [] : try JSON.decode(output).array
        return records.map { dockerBuildCacheEntry($0, apiMinor: apiMinor) }
    }

    func pruneBuildCache(_ request: Request) async throws -> Response {
        let arguments = try buildCachePruneArguments(request)
        guard try await buildCacheBuilderRunning() else {
            return try Response(json: ["CachesDeleted": [], "SpaceReclaimed": 0])
        }
        let output = try await buildCtl(["prune", "--format", "{{json .}}"] + arguments)
        var deleted: [JSON] = []
        var reclaimed: Int64 = 0
        for line in output.split(separator: UInt8(ascii: "\n")) where !line.isEmpty {
            let record = try JSON.decode(Data(line))
            deleted.append(record["id"])
            reclaimed += record["size"].int
        }
        if !deleted.isEmpty { scheduleBuilderTrim(runtime) }
        return try Response(json: ["CachesDeleted": .array(deleted), "SpaceReclaimed": .integer(reclaimed)])
    }

    private func buildCacheBuilderRunning() async throws -> Bool {
        do { return try await runtime.container("buildkit")["status"]["state"].string == "running" } catch {
            if runtimeError(error).status == 404 { return false }
            throw error
        }
    }

    private func buildCtl(_ arguments: [String]) async throws -> Data {
        let stdout = Mutex(Data())
        let stderr = Mutex(Data())
        let runtime = runtime
        let code = try await withTimeout(.seconds(300)) {
            try await runtime.execute(
                "buildkit", request: buildKitRequest(arguments), stdin: nil, started: { _ in }
            ) { stream, data in
                if stream == 1 {
                    try stdout.withLock { try appendBuildCtlOutput(&$0, data) }
                } else {
                    try stderr.withLock { try appendBuildCtlOutput(&$0, data) }
                }
            }
        }
        guard code == 0 else {
            let message = String(decoding: stderr.withLock { $0 }.prefix(512), as: UTF8.self)
            throw APIError(502, "native buildctl \(arguments[0]) exited \(code): \(message)")
        }
        return stdout.withLock { $0 }
    }
}

private func appendBuildCtlOutput(_ buffer: inout Data, _ data: Data) throws {
    guard buffer.count + data.count <= 64 << 20 else { throw APIError(502, "buildctl output exceeds 64 MiB") }
    buffer.append(data)
}

/// Moby replaced the deprecated `Parent` with `Parents` in API 1.42.
func dockerBuildCacheEntry(_ record: JSON, apiMinor: Int) -> JSON {
    var entry: JSON = [
        "ID": record["id"], "Type": record["recordType"], "Description": record["description"],
        "InUse": .bool(record["inUse"].bool), "Shared": .bool(record["shared"].bool),
        "Size": .integer(record["size"].int), "CreatedAt": record["createdAt"],
        "UsageCount": .integer(record["usageCount"].int),
    ]
    if record["lastUsedAt"] != .null { entry["LastUsedAt"] = record["lastUsedAt"] }
    let parents = record["parents"].strings
    if apiMinor < 42 {
        if let parent = parents.first { entry["Parent"] = .string(parent) }
    } else if !parents.isEmpty {
        entry["Parents"] = .strings(parents)
    }
    return entry
}

/// Moby's builder-next translation of `POST /build/prune` into BuildKit prune
/// options: one value per field, an `id` prefix match, exact other fields, and
/// `until` (or its deprecated synonym `unused-for`) as a keep duration. Label
/// filters are accepted and ignored, as in Moby.
func buildCachePruneArguments(_ request: Request, now: Date = Date()) throws -> [String] {
    for (key, values) in request.query {
        guard ["all", "filters", "keep-storage"].contains(key) else {
            throw invalid("build cache prune does not accept query option \(key)")
        }
        guard values.count == 1 else { throw invalid("\(key) accepts one query value") }
    }
    let filters = try request.filters(Set(buildCacheFields + ["until", "unused-for", "label", "label!"]))
    var arguments: [String] = []
    // Moby's BoolValue: absent, empty, 0, no, false and none are false.
    let all = request.value("all").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if !["", "0", "no", "false", "none"].contains(all) { arguments.append("--all") }
    let until = filters["until"].flatMap { $0.isEmpty ? nil : $0 }
    let unusedFor = filters["unused-for"].flatMap { $0.isEmpty ? nil : $0 }
    if until != nil, unusedFor != nil {
        throw invalid("conflicting filters: until and unused-for")
    }
    if let cutoff = try pruneUntil(until ?? unusedFor, now: now) {
        // Moby uses time.Since(cutoff), including timestamp fractions. Rounding
        // both ends to seconds can drop a positive age guard entirely. Subtract
        // whole seconds and nanos separately to retain even a 1 ns difference.
        let reference = now.timeIntervalSince1970
        let whole = Int64(floor(reference))
        var seconds = whole - cutoff.seconds
        var nanos = Int64((reference - Double(whole)) * 1_000_000_000) - Int64(cutoff.nanoseconds)
        if nanos < 0 {
            seconds -= 1
            nanos += 1_000_000_000
        }
        if seconds > 0 || (seconds == 0 && nanos > 0) {
            let fraction = nanos == 0 ? "" : "." + String(format: "%09lld", nanos)
            arguments += ["--keep-duration", "\(seconds)\(fraction)s"]
        }
    }
    let keepStorage = request.value("keep-storage")
    if !keepStorage.isEmpty {
        guard let bytes = Int64(keepStorage) else {
            throw invalid("keep-storage is in bytes and expects an integer, got \(keepStorage)")
        }
        // buildctl takes megabytes and multiplies by 10^6.
        if bytes > 0 { arguments += ["--keep-storage", String(format: "%.6f", Double(bytes) / 1_000_000)] }
    }
    var conditions: [String] = []
    for field in buildCacheFields {
        guard let values = filters[field] else { continue }
        guard values.count <= 1 else { throw invalid("filter \(field) accepts one value") }
        if let value = values.first {
            conditions.append(field + (field == "id" ? "~=" : "==") + value)
        } else {
            conditions.append(field)
        }
    }
    if !conditions.isEmpty { arguments += ["--filter", conditions.joined(separator: ",")] }
    return arguments
}

/// BuildKit frees blocks inside the builder VM, but the builder's disk is a sparse file on the Mac,
/// and only a trim gives those blocks back to macOS. Called after `POST /build/prune` and after
/// Buildx's `Control/Prune` (`docker builder prune` is `docker buildx prune`). BuildKit may finish
/// deleting after the prune returns, so trims run in the background right away, then 2 and 10
/// seconds later, without delaying the response. A failed trim does not fail the prune.
func scheduleBuilderTrim(_ runtime: any ContainerRuntime) {
    Task.detached {
        for delay in [0, 2, 8] {
            try? await Task.sleep(for: .seconds(delay))
            await trimBuilderDisk(runtime)
        }
    }
}

/// `sync` first: ext4 discards blocks only once the journal transaction that freed them has committed.
private func trimBuilderDisk(_ runtime: any ContainerRuntime) async {
    let request: JSON = [
        "Cmd": ["/bin/sh", "-c", "sync && /sbin/fstrim /"], "User": "0:0", "WorkingDir": "/",
        "Env": ["PATH=/usr/bin:/bin:/sbin"], "AttachStdout": true, "AttachStderr": true, "OpenStdin": false,
        "Tty": false,
    ]
    do {
        let code = try await withTimeout(.seconds(300)) {
            try await runtime.execute("buildkit", request: request, stdin: nil, started: { _ in }, output: { _, _ in })
        }
        if code != 0 { FileHandle.standardError.write(Data("DockAir: builder fstrim exited \(code)\n".utf8)) }
    } catch {
        FileHandle.standardError.write(Data("DockAir: builder fstrim: \(error)\n".utf8))
    }
}
