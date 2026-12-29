import Foundation

extension Gateway {
    /// Unlike Docker's compatibility fields, a missing measurement is not zero.
    func resourceReport(_ request: Request) async throws -> Response {
        guard request.query.isEmpty else { throw unsupported("resources query parameters") }
        let records = store.snapshot().containers.values.sorted { $0.name < $1.name }
        let inventory = Dictionary(grouping: try await runtime.containers()) { $0["id"].string }
        var rows = [JSON]()
        for record in records {
            try Task.checkCancellation()
            let candidates = inventory[record.runtimeName] ?? []
            var row: JSON = [
                "id": .string(record.id), "name": .string(record.name),
                "state": .string(candidates.isEmpty ? "dead" : "unverified"),
                "memoryUsageBytes": .null, "memoryLimitBytes": .null, "diskBytes": .null,
            ]
            if candidates.count == 1, let native = candidates.first,
                native["configuration"]["labels"]["io.dockair.id"].string == record.id
            {
                try await measure(record, native: native, row: &row)
            }
            rows.append(row)
        }
        return try Response(json: ["containers": .array(rows)])
    }

    private func measure(_ record: ContainerRecord, native: JSON, row: inout JSON) async throws {
        let name = record.runtimeName
        let state = dockerContainerState(record, native)
        var stats = JSON.null
        if state == "running", native["status"]["state"] == "running" {
            stats = (try? await runtime.stats(name)) ?? .null
            try Task.checkCancellation()
        }
        let disk = try? await runtime.containerDiskUsage(name)
        try Task.checkCancellation()
        // These independent XPC calls take a native name, not a generation.
        // Do not attribute a replacement VM's resource use to the old ID.
        let current = try? await runtime.container(name)
        try Task.checkCancellation()
        guard let current, current["id"].string == name,
            current["configuration"]["labels"]["io.dockair.id"].string == record.id,
            current["configuration"]["creationDate"] == native["configuration"]["creationDate"],
            current["status"]["startedDate"] == native["status"]["startedDate"],
            current["status"]["state"] == native["status"]["state"]
        else { return }
        row["state"] = .string(state)
        if let disk, disk >= 0 { row["diskBytes"] = .integer(disk) }
        for key in ["memoryUsageBytes", "memoryLimitBytes"] {
            if case .integer(let bytes) = stats[key], bytes >= 0 { row[key] = .integer(bytes) }
        }
    }
}
