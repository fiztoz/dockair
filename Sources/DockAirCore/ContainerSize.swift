import Foundation

extension Gateway {
    func inspectContainer(_ request: Request, ref: String) async throws -> Response {
        let includeSize = try containerSizeRequested(request)
        if let pod = try await podMember(ref, details: true) {
            var entry = pod.inspect
            if includeSize {
                entry["SizeRw"] = 0
                entry["SizeRootFs"] = 0
            }
            return try Response(json: entry)
        }
        let (record, native) = try await lookup(ref)
        var entry = containerInspect(
            record, native, networks: store.snapshot().networks, health: healthStates[record.id]?.json)
        if includeSize { entry = try await containerSizeFields(entry, record: record, native: native) }
        return try Response(json: entry)
    }

    /// Shared accounting for system df, ps --size and inspect --size. Apple's
    /// bundle includes the whole root disk and logs, not a Docker writable diff.
    /// Missing/unowned resources and failed measurements retain df's zero
    /// compatibility value; cancellation still stops a batch before the next VM.
    func containerSizeFields(_ entry: JSON, record: ContainerRecord, native: JSON?) async throws -> JSON {
        try Task.checkCancellation()
        let owned = native?["configuration"]["labels"]["io.dockair.id"].string == record.id
        let size = owned ? ((try? await runtime.containerDiskUsage(record.runtimeName)) ?? 0) : 0
        try Task.checkCancellation()
        var entry = entry
        entry["SizeRw"] = .integer(size)
        entry["SizeRootFs"] = .integer(size)
        return entry
    }
}

/// Moby's BoolValue: absent/empty, 0, no, false and none are false after
/// case-folding and whitespace trimming; every other value is true.
func containerSizeRequested(_ request: Request) throws -> Bool {
    guard let values = request.query["size"] else { return false }
    guard values.count == 1 else { throw invalid("size accepts one value") }
    let value = values[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return !["", "0", "no", "false", "none"].contains(value)
}
