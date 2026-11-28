import Foundation

extension ComposeOrchestrator {
    /// Watch may retry an interrupted batch. Only the running root IDs that received the
    /// change can trigger restarts, and an acknowledged ID must not receive it twice.
    func restartWatchServices(
        rootIDs: [String: Set<String>], scope: Set<String>? = nil, completedIDs: Set<String>,
        afterRestart: (String) -> Void
    ) async throws {
        guard !rootIDs.isEmpty else { return }
        try await withProjectLock { _ in
            try await restartServices(
                Array(rootIDs.keys), noDeps: false, rootIDs: rootIDs, scope: scope,
                completedIDs: completedIDs, afterRestart: afterRestart)
        }
    }

    /// Called under the Compose operation lock. Restart uses existing containers, including
    /// stopped and surplus replicas, and never creates, reconciles or replaces an instance.
    func restartServices(
        _ names: [String], noDeps: Bool, rootIDs: [String: Set<String>]? = nil, scope: Set<String>? = nil,
        completedIDs: Set<String> = [], afterRestart: (String) -> Void = { _ in }
    ) async throws {
        let services = project.services.filter { scope?.contains($0.name) ?? true }
        let allNames = Set(services.map(\.name))
        var selected = names.isEmpty ? allNames : Set(names)
        if let unknown = selected.subtracting(allNames).sorted().first {
            throw invalid("unknown Compose service \(unknown)")
        }

        var inventory: [String: [Replica]] = [:]
        if let rootIDs {
            inventory = try await replicas(for: services.filter { selected.contains($0.name) })
            selected = selected.filter { name in
                inventory[name, default: []].contains { instance in
                    guard let current = instance.current, rootIDs[name]?.contains(current["Id"].string) == true
                    else { return false }
                    return current["State"]["Running"].bool || completedIDs.contains(current["Id"].string)
                }
            }
            if selected.isEmpty { return }
        }
        // Services are already in dependency order. Follow only opted-in outgoing edges.
        if !noDeps {
            for service in services where rootIDs?[service.name] == nil {
                if service.dependencyRules.contains(where: { $0.value.restart && selected.contains($0.key) }) {
                    selected.insert(service.name)
                }
            }
        }
        let targets = services.filter { selected.contains($0.name) }
        let remaining = targets.filter { rootIDs?[$0.name] == nil }
        if !remaining.isEmpty {
            inventory.merge(try await replicas(for: remaining)) { existing, _ in existing }
        }
        var ids: [String: [String]] = [:]
        for service in targets {
            let replicas = inventory[service.name, default: []]
            guard replicas.allSatisfy({ $0.staged == nil }) else {
                throw conflict("service \(service.name) has a pending replacement; run up to finish it")
            }
            ids[service.name] = replicas.compactMap { $0.current?["Id"].string }
        }
        let unscaled = Set(targets.filter { $0.replicas == 0 }.map(\.name))
        for service in targets {
            for (name, rule) in service.dependencyRules.sorted(by: { $0.key < $1.key })
            where rule.restart && rule.condition != .started && selected.contains(name) && !unscaled.contains(name) {
                let consumer = rule.required ? nil : service.name
                let dependencies = ids[name, default: []]
                if dependencies.isEmpty {
                    try unavailableDependency(
                        conflict("\(service.name) is missing dependency \(name)"), name: name, optionalFor: consumer)
                } else {
                    try await awaitServices(name, ids: dependencies, condition: rule.condition, optionalFor: consumer)
                }
            }
            for instance in inventory[service.name, default: []] {
                guard let current = instance.current else { continue }
                let id = current["Id"].string
                if let pinned = rootIDs?[service.name] {
                    guard pinned.contains(id), current["State"]["Running"].bool else { continue }
                }
                if !completedIDs.contains(id) {
                    try await runHooks(service.preStop, service: service.name, container: id)
                    _ = try await request("/containers/\(id)/restart", method: "POST")
                    afterRestart(id)
                    try await runHooks(service.postStart, service: service.name, container: id)
                }
            }
        }
    }

}
