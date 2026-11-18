import Foundation

extension Gateway {
    /// A gated, non-forcing cleanup of quiescent managed containers. This is
    /// sequential, not transactional: a later failure cannot restore a VM.
    func pruneContainers(_ request: Request) async throws -> Response {
        guard request.body.isEmpty, request.query.keys.allSatisfy({ $0 == "filters" }),
            (request.query["filters"]?.count ?? 0) <= 1
        else { throw invalid("container prune accepts one filters query and no body") }
        let filters: [String: [String]]
        do { filters = try request.filters(["label", "label!", "until"]) } catch let error as APIError {
            throw error
        } catch { throw invalid("invalid container prune filters JSON") }
        try checkPruneLabels(filters)
        let cutoff = try pruneUntil(filters["until"])

        let candidates = store.snapshot().containers.values.sorted { $0.id < $1.id }
        let removal = try Request(method: "DELETE", uri: "/containers/prune")
        var deleted: [String] = []
        for candidate in candidates {
            try Task.checkCancellation()
            guard !closing else { throw APIError(503, "gateway is closing") }
            if let cutoff {
                guard let created = pruneCreationTime(candidate.created), created <= cutoff else { continue }
            }
            guard pruneMatchesLabels(candidate.config["Labels"], filters) else { continue }
            let (record, native) = try await lookup(candidate.id)
            // An observer can still be committing an exit/restart decision.
            // Do not delete its VM while that completion waits for this gate.
            guard !record.restartPending, monitors[record.id] == nil else { continue }
            if let native {
                guard native["status"]["state"].string == "stopped",
                    native["configuration"]["labels"]["io.dockair.id"].string == record.id
                else { continue }
            }
            try Task.checkCancellation()
            guard !closing else { throw APIError(503, "gateway is closing") }
            // Call the shared removal path directly: handle() would reacquire
            // the non-reentrant mutation gate. Never forward prune query flags.
            do {
                _ = try await deleteContainer(removal, ref: record.id)
            } catch {
                let failure = runtimeError(error)
                throw APIError(
                    failure.status,
                    "container prune stopped after \(deleted.count) completed removals: \(failure.message)")
            }
            deleted.append(record.id)
        }
        // Native writable-layer accounting is unavailable. Zero is an
        // unmeasured compatibility value, not a claim that no space was freed.
        emitPruneCompletion("container", reclaimed: 0)
        return try Response(json: ["ContainersDeleted": .strings(deleted), "SpaceReclaimed": 0])
    }
}

/// Prune label groups follow Moby 26: every positive condition must match,
/// and a present negative group excludes items matching all of its conditions.
func checkPruneLabels(_ filters: [String: [String]]) throws {
    for value in (filters["label"] ?? []) + (filters["label!"] ?? []) {
        guard !value.isEmpty, !value.hasPrefix("=") else { throw invalid("label filter needs a nonempty key") }
    }
}

func pruneMatchesLabels(_ labels: JSON, _ filters: [String: [String]]) -> Bool {
    matchesLabels(labels, filters["label"]) && (filters["label!"] == nil || !matchesLabels(labels, filters["label!"]))
}
