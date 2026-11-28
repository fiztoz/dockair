import Foundation

/// Moby's marker for volumes created implicitly by a container mount.
let anonymousVolumeLabel = "com.docker.volume.anonymous"

extension Gateway {
    /// A gated cleanup of unreferenced volumes. Like container prune, this is
    /// sequential, not transactional: a later failure cannot restore data.
    func pruneVolumes(_ request: Request, apiMinor: Int) async throws -> Response {
        guard request.body.isEmpty, request.query.keys.allSatisfy({ $0 == "filters" }),
            (request.query["filters"]?.count ?? 0) <= 1
        else { throw invalid("volume prune accepts one filters query and no body") }
        var filters: [String: [String]]
        do { filters = try request.filters(["label", "label!", "all"]) } catch let error as APIError {
            throw error
        } catch { throw invalid("invalid volume prune filters JSON") }
        try checkPruneLabels(filters)
        // API 1.42 limited the default to anonymous volumes; older clients
        // keep pruning every unused volume, as Moby adds `all=true` for them.
        if apiMinor < 42 { filters["all", default: []].append("true") }
        let all = try pruneBool("all", filters["all"])

        let snapshot = store.snapshot()
        let used = Set(snapshot.containers.values.flatMap { $0.mounts.map(\.name) }).union(
            snapshot.enginePodVolumeNamesInUse)
        let owned = snapshot.enginePodVolumes.values.filter {
            enginePodProject != nil && $0["Labels"]["com.docker.compose.project"].optionalString == enginePodProject
        }
        let candidates = (Array(snapshot.volumes.values) + owned).sorted { $0["Name"].string < $1["Name"].string }
        var deleted: [String] = []
        var reclaimed: Int64 = 0
        for volume in candidates {
            try Task.checkCancellation()
            guard !closing else { throw APIError(503, "gateway is closing") }
            let name = volume["Name"].string
            let enginePod = snapshot.enginePodVolumes[name] != nil
            guard !used.contains(name),
                all || volume["Labels"].object[anonymousVolumeLabel] != nil
                    || (enginePod && volume["Anonymous"] == true),
                pruneMatchesLabels(volume["Labels"], filters)
            else { continue }
            let bytes = allocatedBytes(enginePod ? volume["Mountpoint"].string : store.directory + "/volumes/" + name)
            do {
                if enginePod {
                    try await removeEnginePodVolume(volume)
                } else {
                    try store.removeVolume(name)
                    emitVolumeEvent("destroy", volume: volume)
                }
            } catch {
                let failure = runtimeError(error)
                throw APIError(
                    failure.status, "volume prune stopped after \(deleted.count) completed removals: \(failure.message)"
                )
            }
            deleted.append(name)
            reclaimed += bytes
        }
        emitPruneCompletion("volume", reclaimed: reclaimed)
        return try Response(json: ["VolumesDeleted": .strings(deleted), "SpaceReclaimed": .integer(reclaimed)])
    }
}

/// Go `strconv.ParseBool` spellings; distinct values conflict, as in Moby.
func pruneBool(_ key: String, _ values: [String]?) throws -> Bool {
    let values = Set(values ?? [])
    guard values.count <= 1 else { throw invalid("invalid filter '\(key)': conflicting values") }
    guard let value = values.first else { return false }
    if ["1", "t", "T", "TRUE", "true", "True"].contains(value) { return true }
    if ["0", "f", "F", "FALSE", "false", "False"].contains(value) { return false }
    throw invalid("invalid filter '\(key)=\(value)'")
}

/// Disk blocks held by a volume's backing, including sparse ext4 images.
/// Measurement is advisory: unreadable entries count as zero.
func allocatedBytes(_ path: String) -> Int64 {
    let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey]
    let root = URL(fileURLWithPath: path)
    var total = Int64((try? root.resourceValues(forKeys: Set(keys)))?.totalFileAllocatedSize ?? 0)
    guard
        let entries = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, errorHandler: { _, _ in true })
    else { return total }
    for case let entry as URL in entries {
        total += Int64((try? entry.resourceValues(forKeys: Set(keys)))?.totalFileAllocatedSize ?? 0)
    }
    return total
}
