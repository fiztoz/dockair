import Foundation

extension Gateway {
    /// Called under the mutation gate. Restart policy updates are store-only;
    /// they never start a container or reset its restart manager state.
    func updateContainer(_ request: Request, ref: String) async throws -> Response {
        guard request.query.isEmpty else { throw invalid("container update does not accept query parameters") }
        let body = try request.json()
        // Docker sends zero/empty resource defaults, but these three fields are
        // pointers: even zero or false is a requested runtime resource change.
        for key in ["PidsLimit", "MemorySwappiness", "OomKillDisable"] where body[key] != .null {
            throw unsupported("container update option \(key)")
        }
        try checkFields(body, allowed: ["RestartPolicy"])
        try validateRestartPolicy(body["RestartPolicy"])

        let name = body["RestartPolicy"]["Name"].string
        let (record, native) = try await lookup(ref)
        guard let native else { throw conflict("native container is missing: \(record.name)") }
        guard native["configuration"]["labels"]["io.dockair.id"].string == record.id else {
            throw conflict("container ownership changed before update")
        }
        if record.config["HostConfig"]["AutoRemove"].bool, !name.isEmpty, name != "no" {
            throw conflict("AutoRemove cannot be combined with a restart policy")
        }

        // Moby treats an omitted or empty Name as no-op, not policy "no".
        if !name.isEmpty {
            let policy: JSON = [
                "Name": .string(name),
                "MaximumRetryCount": .integer(body["RestartPolicy"]["MaximumRetryCount"].int),
            ]
            var next = record
            next.config["HostConfig"]["RestartPolicy"] = policy
            let cancelRetry = next.restartPending && !restartAfterExit(next, code: next.exitCode ?? 0)
            try store.update { snapshot in
                snapshot.containers[record.id]?.config["HostConfig"]["RestartPolicy"] = policy
                if cancelRetry { snapshot.containers[record.id]?.restartPending = false }
            }
            // Publish in-memory changes only after the atomic save succeeds.
            // Eligible pending retries retain their exact deadline and backoff.
            if cancelRetry { restartDeadlines.removeValue(forKey: record.id) }
            // An explicit update before first reconciliation must not turn a
            // stopped container into a startup restart. Other IDs retain their
            // normal startup supervision; a new Gateway uses the stored policy.
            if startupSupervision == nil { startupSupervision = Set(store.snapshot().containers.keys) }
            startupSupervision?.remove(record.id)
            if stoppedObservedRun(record, native) { evaluatedStoppedRuns[record.id] = record.runID }
        }

        var labels = record.config["Labels"]
        labels["name"] = .string(record.name)
        labels["image"] = record.config["Image"]
        emit("container", "update", record.id, labels: labels)
        return try Response(200, json: ["Warnings": []])
    }
}
