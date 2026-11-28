import Foundation

extension Gateway {
    /// A gated cleanup of unused custom networks. Like the other prunes, this
    /// is sequential, not transactional: a later failure cannot restore one.
    func pruneNetworks(_ request: Request) async throws -> Response {
        guard request.body.isEmpty, request.query.keys.allSatisfy({ $0 == "filters" }),
            (request.query["filters"]?.count ?? 0) <= 1
        else { throw invalid("network prune accepts one filters query and no body") }
        let filters: [String: [String]]
        do { filters = try request.filters(["label", "label!", "until"]) } catch let error as APIError {
            throw error
        } catch { throw invalid("invalid network prune filters JSON") }
        try checkPruneLabels(filters)
        let cutoff = try pruneUntil(filters["until"])

        let candidates = store.snapshot().networks.values.sorted { $0["Name"].string < $1["Name"].string }
        var deleted: [String] = []
        for record in candidates {
            try Task.checkCancellation()
            guard !closing else { throw APIError(503, "gateway is closing") }
            if let cutoff {
                guard let created = pruneCreationTime(record["Created"].string), created <= cutoff else { continue }
            }
            guard pruneMatchesLabels(record["Labels"], filters), !networkInUse(record),
                try await !nativeNetworkAttachments(record)
            else { continue }
            try Task.checkCancellation()
            guard !closing else { throw APIError(503, "gateway is closing") }
            do { try await removeNetwork(record) } catch {
                let failure = runtimeError(error)
                throw APIError(
                    failure.status,
                    "network prune stopped after \(deleted.count) completed removals: \(failure.message)")
            }
            deleted.append(record["Name"].string)
        }
        let snapshot = store.snapshot()
        if let enginePodProject, !snapshot.enginePodNetworks.isEmpty {
            for net in try await podNetworkObjects() where snapshot.enginePodNetworks[net["Id"].string] != nil {
                guard net["Labels"]["com.docker.compose.project"] == .string(enginePodProject),
                    pruneMatchesLabels(net["Labels"], filters), !enginePodNetworkInUse(net, snapshot: snapshot)
                else { continue }
                if let cutoff {
                    guard let created = pruneCreationTime(net["Created"].string), created <= cutoff else { continue }
                }
                try Task.checkCancellation()
                guard !closing else { throw APIError(503, "gateway is closing") }
                try removeEnginePodNetwork(net)
                deleted.append(net["Name"].string)
            }
        }
        emitPruneCompletion("network", reclaimed: 0)
        return try Response(json: ["NetworksDeleted": .strings(deleted)])
    }
}
