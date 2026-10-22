import Foundation

extension Gateway {
    /// `docker system df` in the legacy (API < 1.52) shape, where clients derive
    /// totals and reclaimable space from the per-object entries.
    func systemDiskUsage(_ request: Request, apiMinor: Int) async throws -> Response {
        for key in request.query.keys where !["type", "verbose"].contains(key) {
            throw invalid("disk usage does not accept query option \(key)")
        }
        var kinds: Set = ["container", "image", "volume", "build-cache"]
        if apiMinor >= 42, let requested = request.query["type"] {
            for kind in requested where !kinds.contains(kind) { throw invalid("unknown object type: \(kind)") }
            kinds = Set(requested)
        }
        var result: JSON = [:]
        if kinds.contains("image") {
            let (layers, images) = try await imageDiskUsageEntries()
            result["LayersSize"] = .integer(layers)
            result["Images"] = .array(images)
        }
        if kinds.contains("container") { result["Containers"] = .array(try await containerDiskUsageEntries()) }
        if kinds.contains("volume") { result["Volumes"] = .array(volumeDiskUsageEntries()) }
        // Apple's builder keeps its cache inside the builder VM, without an API.
        if kinds.contains("build-cache") { result["BuildCache"] = [] }
        return try Response(json: result)
    }

    /// One entry per image ID. Apple measures content and unpacked snapshots
    /// by the references it treats as active, so an image's footprint is what
    /// would become reclaimable without it, and its unique share is what only
    /// it holds. That costs two store scans per image plus one baseline.
    private func imageDiskUsageEntries() async throws -> (Int64, [JSON]) {
        let natives = try await runtime.containers()
        let usedDigests = natives.map { $0["configuration"]["image"]["descriptor"]["digest"].string }
        let usedReferences = natives.map { $0["configuration"]["image"]["reference"].string }
        let groups = Dictionary(grouping: try await runtime.images()) {
            $0["configuration"]["descriptor"]["digest"].string
        }
        let all = Set(groups.values.joined().map(imageStoreReference))
        let baseline = try await runtime.imageDiskUsage(activeReferences: all)
        var entries: [JSON] = []
        for (digest, images) in groups.sorted(by: { $0.key < $1.key }) where !digest.isEmpty {
            let references = Set(images.map(imageStoreReference))
            let alone = try await runtime.imageDiskUsage(activeReferences: references)
            let without = try await runtime.imageDiskUsage(activeReferences: all.subtracting(references))
            let size = max(alone.total - alone.reclaimable, 0)
            let unique = min(max(without.reclaimable - baseline.reclaimable, 0), size)
            var entry = imageSummary(images[0])
            var tags: [JSON] = []
            var digests: [JSON] = []
            for image in images.sorted(by: { imageStoreReference($0) < imageStoreReference($1) }) {
                let split = imageRepoReferences(image["configuration"]["name"].string)
                tags += split.tags.array
                digests += split.digests.array
            }
            entry["RepoTags"] = .array(tags)
            entry["RepoDigests"] = .array(digests)
            entry["Size"] = .integer(size)
            entry["VirtualSize"] = .integer(size)
            entry["SharedSize"] = .integer(size - unique)
            entry["Containers"] = .integer(
                Int64(
                    zip(usedDigests, usedReferences).filter { $0.0 == digest || references.contains($0.1) }.count))
            entries.append(entry)
        }
        return (baseline.total, entries)
    }

    /// Container summaries with the allocated size of each native bundle. The
    /// bundle holds the whole root disk, so this is an upper bound on Docker's
    /// writable-layer size when APFS clones share blocks with the image.
    private func containerDiskUsageEntries() async throws -> [JSON] {
        let natives = Dictionary(
            try await runtime.containers().map { ($0["id"].string, $0) }, uniquingKeysWith: { _, new in new })
        let snapshot = store.snapshot()
        var entries: [JSON] = []
        for record in snapshot.containers.values.sorted(by: { $0.id < $1.id }) {
            let native = natives[record.runtimeName]
            var entry = containerSummary(
                record, native, networks: snapshot.networks, health: healthStates[record.id]?.json)
            let owned = native?["configuration"]["labels"]["io.dockair.id"].string == record.id
            let size = owned ? ((try? await runtime.containerDiskUsage(record.runtimeName)) ?? 0) : 0
            entry["SizeRw"] = .integer(size)
            entry["SizeRootFs"] = .integer(size)
            entries.append(entry)
        }
        return entries
    }

    private func volumeDiskUsageEntries() -> [JSON] {
        let snapshot = store.snapshot()
        return snapshot.volumes.values.sorted { $0["Name"].string < $1["Name"].string }.map { volume in
            let name = volume["Name"].string
            var entry = volume
            entry["UsageData"] = [
                "Size": .integer(allocatedBytes(store.directory + "/volumes/" + name)),
                "RefCount": .integer(
                    Int64(snapshot.containers.values.filter { $0.mounts.contains { $0.name == name } }.count)),
            ]
            return entry
        }
    }
}
