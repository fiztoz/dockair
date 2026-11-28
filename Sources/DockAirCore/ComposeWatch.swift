import Darwin
import Foundation

private struct WatchedInput {
    let rule: ComposeWatchRule
    var observed: ComposeWatchTree
    var previous: ComposeWatchTree
    var lastBuild: ComposeWatchTree

    init(_ rule: ComposeWatchRule) throws {
        self.rule = rule
        observed = try composeWatchSnapshot(rule)
        previous = observed
        lastBuild = rule.action == .rebuild ? observed : [:]
    }
}

private struct WatchDelivery {
    var applied: ComposeWatchTree
    var pendingExec = false
    var initialDelivery = false

    // A stock guest exec can fail after applying a prefix of the batch. Keep only
    // the attempted paths/kinds until the next successful transfer to this guest.
    var uncertainFiles = Set<String>()
    var uncertainDirectories = Set<String>()

    init(_ input: WatchedInput, baseline: ComposeWatchTree) {
        initialDelivery = input.rule.initialSync
        applied = initialDelivery || input.rule.action == .rebuild ? [:] : baseline
    }

    func delta(to observed: ComposeWatchTree) -> ComposeWatchDelta {
        var changes = ComposeWatchDelta(from: applied, to: observed)
        guard !uncertainFiles.isEmpty || !uncertainDirectories.isEmpty else { return changes }
        let retry = uncertainFiles.union(uncertainDirectories).filter { observed[$0] != nil }
        changes.changed = Set(changes.changed).union(retry).sorted()
        changes.removedFiles = Set(changes.removedFiles).union(
            uncertainFiles.filter { observed[$0]?.directory != false }
        ).sorted()
        changes.removedDirectories = Set(changes.removedDirectories)
            .union(uncertainDirectories.filter { observed[$0]?.directory != true }).sorted()
        return changes
    }

    mutating func recordUncertain(_ changes: ComposeWatchDelta, observed: ComposeWatchTree) {
        uncertainFiles.formUnion(changes.removedFiles)
        uncertainDirectories.formUnion(changes.removedDirectories)
        for path in changes.changed {
            if observed[path]?.directory == true {
                uncertainDirectories.insert(path)
            } else {
                uncertainFiles.insert(path)
            }
        }
    }
}

private struct WatchedReplica {
    var rules: [WatchDelivery]
    var restart: UUID?
    var synchronized = false
}

struct ComposeWatchedService {
    let service: ComposeService
    private var inputs: [WatchedInput]
    private var replicas: [String: WatchedReplica] = [:]
    fileprivate var awaitingTargets = false

    init(_ service: ComposeService) throws {
        self.service = service
        inputs = try service.watch.map(WatchedInput.init)
    }

    mutating func scan() throws -> Bool {
        let next = try inputs.map { try composeWatchSnapshot($0.rule) }
        let changed = inputs.indices.contains { next[$0] != inputs[$0].observed }
        guard changed else { return false }
        for i in inputs.indices {
            inputs[i].previous = inputs[i].observed
            inputs[i].observed = next[i]
        }
        return true
    }

    /// Start callbacks can be separated by health waits. Keep the service's original observation
    /// until its next scan so an edit during startup reaches even the first replica.
    mutating func initialSync(
        to container: String, transfer: (ComposeWatchRule, String, ComposeWatchDelta) async throws -> Void
    ) async throws {
        var replica = WatchedReplica(rules: inputs.map { WatchDelivery($0, baseline: $0.observed) })
        defer { replicas[container] = replica }
        for i in inputs.indices where inputs[i].rule.initialSync {
            let latest = try composeWatchSnapshot(inputs[i].rule)
            let changes = ComposeWatchDelta(from: [:], to: latest)
            do { try await transfer(inputs[i].rule, container, changes) } catch {
                replica.rules[i].recordUncertain(changes, observed: latest)
                throw error
            }
            replica.rules[i].applied = latest
            replica.rules[i].initialDelivery = false
        }
    }

    mutating func reconcileMembership(
        _ containers: [String], transfer: (ComposeWatchRule, String, ComposeWatchDelta) async throws -> Void
    ) async throws {
        let active = Set(containers)
        replicas = replicas.filter { active.contains($0.key) }
        var firstFailure: Error?
        for id in containers where replicas[id] == nil {
            try Task.checkCancellation()
            do { try await initialSync(to: id, transfer: transfer) } catch {
                try Task.checkCancellation()
                if firstFailure == nil { firstFailure = error }
            }
        }
        if let firstFailure { throw firstFailure }
    }

    var needsRebuild: Bool {
        inputs.contains { $0.rule.action == .rebuild && $0.lastBuild != $0.observed }
    }

    mutating func didRebuild() {
        for i in inputs.indices where inputs[i].rule.action == .rebuild { inputs[i].lastBuild = inputs[i].observed }
    }

    mutating func synchronize(
        to containers: [String], rebuilt: Bool = false,
        transfer: (ComposeWatchRule, String, ComposeWatchDelta) async throws -> Void
    ) async throws {
        let active = Set(containers)
        replicas = replicas.filter { active.contains($0.key) }
        var firstFailure: Error?
        for id in containers {
            try Task.checkCancellation()
            var replica = replicas[id] ?? WatchedReplica(rules: inputs.map { WatchDelivery($0, baseline: $0.previous) })
            replica.synchronized = false
            do {
                try await synchronize(to: id, replica: &replica, rebuilt: rebuilt, transfer: transfer)
                replica.synchronized = true
            } catch {
                try Task.checkCancellation()
                if firstFailure == nil { firstFailure = error }
            }
            replicas[id] = replica
        }
        if let firstFailure { throw firstFailure }
    }

    private func synchronize(
        to container: String, replica: inout WatchedReplica, rebuilt: Bool,
        transfer: (ComposeWatchRule, String, ComposeWatchDelta) async throws -> Void
    ) async throws {
        var synced = 0
        for i in inputs.indices {
            let rule = inputs[i].rule
            guard rule.action != .rebuild else { continue }
            let changes = replica.rules[i].delta(to: inputs[i].observed)
            guard !changes.isEmpty else {
                replica.rules[i].initialDelivery = false
                continue
            }
            if rule.action.synchronizes {
                do { try await transfer(rule, container, changes) } catch {
                    replica.rules[i].recordUncertain(changes, observed: inputs[i].observed)
                    throw error
                }
                replica.rules[i].uncertainFiles.removeAll()
                replica.rules[i].uncertainDirectories.removeAll()
                synced += changes.changed.count + changes.removedFiles.count + changes.removedDirectories.count
            }
            // The content has reached this guest independently of a later restart/exec.
            replica.rules[i].applied = inputs[i].observed
            if !replica.rules[i].initialDelivery {
                if rule.action == .syncExec { replica.rules[i].pendingExec = true }
                if !rebuilt && (rule.action == .restart || rule.action == .syncRestart) { replica.restart = UUID() }
            }
            replica.rules[i].initialDelivery = false
        }
        if synced > 0 { watchMessage("Synced \(synced) \(synced == 1 ? "path" : "paths") to \(service.name)") }
    }

    var restartTickets: [String: UUID] {
        replicas.compactMapValues { $0.synchronized ? $0.restart : nil }
    }

    func hasIncompleteTransfer(for tickets: [String: UUID]) -> Bool {
        tickets.keys.contains { id in
            guard let replica = replicas[id] else { return false }
            return replica.restart != nil && !replica.synchronized
        }
    }

    mutating func finishRestarts(_ tickets: [String: UUID]) {
        for (id, ticket) in tickets where replicas[id]?.restart == ticket { replicas[id]?.restart = nil }
    }

    mutating func executeHooks(docker: ([String]) async throws -> Void) async throws {
        var firstFailure: Error?
        for id in replicas.keys.sorted() where replicas[id]?.synchronized == true && replicas[id]?.restart == nil {
            do { try await executeHooks(in: id, docker: docker) } catch {
                try Task.checkCancellation()
                if firstFailure == nil { firstFailure = error }
            }
        }
        if let firstFailure { throw firstFailure }
    }

    private mutating func executeHooks(in container: String, docker: ([String]) async throws -> Void) async throws {
        for i in inputs.indices where replicas[container]?.rules[i].pendingExec == true {
            guard let command = inputs[i].rule.exec else { throw invalid("sync+exec requires a command") }
            var args = ["exec"]
            if let user = command.user { args += ["--user", user] }
            if let directory = command.workingDirectory { args += ["--workdir", directory] }
            for variable in command.environment { args += ["--env", variable] }
            watchMessage("Running watch command for \(service.name)")
            try await docker(args + [container] + command.command)
            replicas[container]?.rules[i].pendingExec = false
        }
    }
}

struct ComposeWatchRestarts {
    private var tickets: [String: [String: UUID]] = [:]
    private var completed: Set<String> = []

    /// An edit arriving during a failed restart receives a fresh ticket. Finish the old batch
    /// before consuming the new one so retries retain progress without swallowing a later edit.
    mutating func apply(
        to states: inout [ComposeWatchedService],
        restart: ([String: Set<String>], Set<String>, (String) -> Void) async throws -> Void
    ) async throws {
        while true {
            if tickets.isEmpty {
                for state in states {
                    let requests = state.restartTickets
                    if !requests.isEmpty { tickets[state.service.name] = requests }
                }
            }
            guard !tickets.isEmpty else { return }
            // A later sync may have written only part of a configuration file. Resume the
            // saved restart after that replica has reconciled its transfer or left the project.
            for state in states {
                if let requests = tickets[state.service.name], state.hasIncompleteTransfer(for: requests) { return }
            }
            let ids = tickets.mapValues { Set($0.keys) }
            watchMessage("Restarting \(ids.keys.sorted().joined(separator: ", "))")
            try await restart(ids, completed) { completed.insert($0) }
            for i in states.indices {
                if let requests = tickets[states[i].service.name] { states[i].finishRestarts(requests) }
            }
            tickets.removeAll()
            completed.removeAll()
        }
    }
}

private func watchMessage(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

/// Darwin FSEvents returns physical paths. Foundation can abbreviate an existing /private/tmp
/// or /private/var path even after resolvingSymlinksInPath; that spelling misses every edit.
func physicalComposeWatchPath(_ path: String) throws -> String {
    var ancestor = path
    var missing: [String] = []
    while true {
        if let physical = realpath(ancestor, nil) {
            defer { free(physical) }
            return missing.reversed().reduce(String(cString: physical)) { ($0 as NSString).appendingPathComponent($1) }
        }
        guard errno == ENOENT || errno == ENOTDIR, ancestor != "/" else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        missing.append((ancestor as NSString).lastPathComponent)
        ancestor = (ancestor as NSString).deletingLastPathComponent
    }
}

private func watchEvents(for rules: [ComposeWatchRule]) throws -> FileChanges {
    let paths = try Set(rules.map { try physicalComposeWatchPath($0.path) })
    var directories: Set<String> = []
    for path in paths {
        var ancestor = URL(fileURLWithPath: path).deletingLastPathComponent()
        var directory: ObjCBool = false
        while !FileManager.default.fileExists(atPath: ancestor.path, isDirectory: &directory) || !directory.boolValue {
            guard ancestor.path != "/" else { throw invalid("could not watch \(path)") }
            ancestor.deleteLastPathComponent()
        }
        directories.insert(ancestor.path)
    }
    return try FileChanges(paths: directories.sorted(), matching: paths.sorted())
}

extension ComposeOrchestrator {
    public func watch(
        services names: [String], start: Bool, build: ComposeBuildMode = .always, wait: Bool = false,
        noDeps: Bool = false, waitTimeout: Int64 = 0
    ) async throws {
        let selected = Set(names)
        if let unknown = selected.subtracting(project.services.map(\.name)).sorted().first {
            throw invalid("unknown Compose service \(unknown)")
        }
        let services = project.services.filter { (selected.isEmpty || selected.contains($0.name)) && !$0.watch.isEmpty }
        guard !services.isEmpty else { throw invalid("no selected Compose service has develop.watch rules") }
        var scope = selected
        if !noDeps {
            for service in project.services.reversed() where scope.contains(service.name) {
                scope.formUnion(service.dependencyRules.keys)
            }
        }
        let watchScope = selected.isEmpty ? nil : scope
        let events = try watchEvents(for: services.flatMap(\.watch))
        defer { withExtendedLifetime(events) {} }
        var states = try services.map(ComposeWatchedService.init)
        func initialSync(_ service: ComposeService, id: String) async throws {
            guard let i = states.firstIndex(where: { $0.service.name == service.name }) else { return }
            try await states[i].initialSync(to: id, transfer: transfer)
        }
        if start {
            // A health-dependent service can need its synced config before the dependent starts.
            try await run(
                .up(wait: wait, build: build, only: noDeps ? names : [], waitTimeout: waitTimeout),
                selecting: selected.isEmpty ? nil : selected,
                rebuilding: [], afterStart: initialSync)
        } else {
            var running: [(ComposeService, [String])] = []
            for service in services { running.append((service, try await runningWatchContainers(service))) }
            for (service, ids) in running {
                for id in ids { try await initialSync(service, id: id) }
            }
        }
        let changes = ComposeWatchChanges()
        let files = events.stream
        let membershipPath = try composeWatchMembershipPath(project: project.name)
        var restarts = ComposeWatchRestarts()
        watchMessage("Watching \(project.name) for changes")
        try await withThrowingDiscardingTaskGroup { group in
            group.addTask { for await _ in files { changes.signal(.files) } }
            group.addTask {
                await observeComposeWatchMembership(socket: socket, path: membershipPath, changes: changes)
            }
            defer { group.cancelAll() }
            for await _ in changes.stream {
                try await Task.sleep(for: .milliseconds(100))
                try await applyWatchChanges(changes.take(), to: &states, scope: watchScope, restarts: &restarts)
            }
        }
        try Task.checkCancellation()
    }

    private func applyWatchChanges(
        _ reasons: Set<ComposeWatchChanges.Reason>, to states: inout [ComposeWatchedService],
        scope watchScope: Set<String>?, restarts: inout ComposeWatchRestarts
    ) async throws {
        var targets: [String: [String]] = [:]
        for i in states.indices {
            try Task.checkCancellation()
            let name = states[i].service.name
            do {
                let edited = try reasons.contains(.files) && states[i].scan()
                if edited || (reasons.contains(.membership) && states[i].awaitingTargets) {
                    states[i].awaitingTargets = true
                    let ids = try await watchTargets(states[i].service)
                    if ids.isEmpty {
                        try await states[i].reconcileMembership([], transfer: transfer)
                        continue
                    }
                    states[i].awaitingTargets = false
                    targets[name] = ids
                } else if reasons.contains(.membership) {
                    let ids = try await watchTargets(states[i].service)
                    try await states[i].reconcileMembership(ids, transfer: transfer)
                }
            } catch {
                try Task.checkCancellation()
                watchMessage("Watch action failed for \(name): \(error)")
            }
        }
        var rebuilding = Set(
            states.filter { targets[$0.service.name] != nil && $0.needsRebuild }.map { $0.service.name })
        if !rebuilding.isEmpty {
            let names = rebuilding.sorted().joined(separator: ", ")
            do {
                watchMessage("Rebuilding \(names)")
                try await run(
                    .up(wait: false), selecting: rebuilding, rebuilding: rebuilding, watchScope: watchScope)
                for i in states.indices where rebuilding.contains(states[i].service.name) {
                    states[i].didRebuild()
                }
                watchMessage("Rebuilt \(names)")
            } catch {
                try Task.checkCancellation()
                watchMessage("Watch action failed for \(names): \(error)")
                for name in rebuilding { targets.removeValue(forKey: name) }
                rebuilding.removeAll()
            }
        }
        for i in states.indices {
            let name = states[i].service.name
            guard var ids = targets[name] else { continue }
            do {
                if rebuilding.contains(name) {
                    states[i].awaitingTargets = true
                    ids = try await watchTargets(states[i].service)
                    states[i].awaitingTargets = ids.isEmpty
                }
                try await states[i].synchronize(to: ids, rebuilt: rebuilding.contains(name), transfer: transfer)
            } catch {
                try Task.checkCancellation()
                watchMessage("Watch action failed for \(name): \(error)")
            }
        }
        do {
            try await restarts.apply(to: &states) { ids, completed, record in
                try await restartWatchServices(
                    rootIDs: ids, scope: watchScope, completedIDs: completed, afterRestart: record)
            }
        } catch {
            try Task.checkCancellation()
            watchMessage("Watch restart failed: \(error)")
        }
        for i in states.indices where !states[i].awaitingTargets {
            do { try await states[i].executeHooks(docker: docker) } catch {
                try Task.checkCancellation()
                watchMessage("Watch action failed for \(states[i].service.name): \(error)")
            }
        }
    }

    /// A private gateway restart leaves the guest running. Retry the read-only target lookup before
    /// passing its immutable ID to a writer. Ownership and service state errors reach the caller.
    private func watchTargets(_ service: ComposeService) async throws -> [String] {
        let deadline = ContinuousClock.now + .seconds(30)
        while true {
            do { return try await runningWatchContainers(service) } catch let error as APIError { throw error } catch {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw error }
                try await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func transfer(_ rule: ComposeWatchRule, to id: String, changes: ComposeWatchDelta) async throws {
        guard !changes.isEmpty else { return }
        try await syncComposeWatch(
            socket: socket, containerID: id, rule: rule, changed: changes.changed,
            removedFiles: changes.removedFiles, removedDirectories: changes.removedDirectories)
    }
}
