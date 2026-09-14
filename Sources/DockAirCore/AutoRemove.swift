import Foundation

extension Gateway {
    /// Called under the mutation gate after exit observation. The native VM is
    /// retained until its status/logs can be observed; DockAir owns final removal.
    func removeExitedContainers(_ native: [String: JSON]) async {
        for record in store.snapshot().containers.values where record.config["HostConfig"]["AutoRemove"].bool {
            guard !closing, !Task.isCancelled else { return }
            guard monitors[record.id] == nil else { continue }
            if let current = native[record.runtimeName] {
                guard current["configuration"]["labels"]["io.dockair.id"].string == record.id,
                    current["status"]["state"].string == "stopped",
                    current["status"]["startedDate"].optionalString != nil
                else { continue }
            }
            do {
                _ = try await deleteContainer(
                    Request(method: "DELETE", uri: "/containers/\(record.id)?v=1"), ref: record.id, automatic: true)
            } catch {
                // Missing native resources can be the result of a successful
                // delete whose subsequent state save failed. Keep retrying.
                FileHandle.standardError.write(
                    Data("DockAir: automatic removal of \(record.name) failed: \(error)\n".utf8))
            }
        }
    }
}
