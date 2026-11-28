import Containerization
import Foundation

extension Supervisor {
    var managerID: String { Self.deviceID("da-manager", podID: plan.id) }

    func resolve(_ name: String, pin: String?) throws -> String {
        guard let state = states[name], let id = physical[name] else { throw Failure("unknown member") }
        try require(pin == nil || pin == state.incarnation, "stale member incarnation")
        return id
    }

    func checkRunning(_ name: String, target: String) throws {
        try require(
            !stopping && physical[name] == target && states[name]?.state == "running", "member is no longer running")
    }

    func status() -> Reply {
        var result = Reply()
        result.members = states
        if plan.deferMemberStart == true {
            result.deferMemberStart = true
            result.supportsMemberSecurityOptions = true
            result.supportsHealthChecks = true
        }
        if plan.liveReplacement == true { result.retainedIncarnations = retained.sorted() }
        if ownerTemplate != nil {
            result.supportsOwnerEnrollment = true
            result.addedOwners = addedOwners.sorted()
            let shared = Set(members.values.filter { plan.owner(of: $0) != $0.name }.map { plan.owner(of: $0) })
            result.replaceableOwners = members.values.filter {
                $0.name == plan.owner(of: $0) && !shared.contains($0.name)
            }.map(\.name).sorted()
            var groups: [String: [String]] = [:]
            for owner in shared where replacementDevices[owner] != nil || ownerSwap?.candidate.name == owner {
                groups[owner] = members.values.filter { $0.name != owner && plan.owner(of: $0) == owner }
                    .map(\.name).sorted()
            }
            result.replaceableOwnerGroups = groups
            result.staleFollowers = staleFollowers.sorted()
            result.retainedIncarnations = retained.sorted()
        }
        if plan.projectManagerRoots != nil {
            result.replaceableFollowers = members.values.filter {
                $0.name != plan.owner(of: $0) && replacementDevices[plan.owner(of: $0)] != nil
            }.map(\.name).sorted()
            result.enrollableOwners = replacementDevices.keys.filter { states[$0] != nil }.sorted()
            result.liveBindOwners = result.enrollableOwners
            result.addedFollowers = addedFollowers.sorted()
        }
        if let project {
            var endpoints: [String: [ProjectEndpoint]] = [:]
            for member in members.values { endpoints[member.name] = project.endpoints[plan.owner(of: member)] ?? [] }
            result.endpoints = endpoints
            result.publishedPorts = publishedPorts
        }
        return result
    }

    func persistStatus() throws {
        guard plan.liveReplacement == true else { return }
        let data = try JSONEncoder().encode(status())
        try data.write(to: URL(fileURLWithPath: work + "/live-state.json"), options: .atomic)
    }

    func registerManager(owner: String, root: String?) async throws {
        guard let root, let pod = pods[owner],
            let binary = plan.managerBinary, let stage = plan.replacementDir
        else {
            throw Failure("incomplete manager configuration")
        }
        let toolDirectory = (binary as NSString).deletingLastPathComponent
        try await pod.addContainer(managerID, rootfs: .block(format: "ext4", source: root, destination: "/")) {
            c in
            c.cpus = 1
            c.memoryInBytes = 64 * 1024 * 1024
            c.mounts.append(.share(source: toolDirectory, destination: "/tool", options: ["ro"]))
            c.mounts.append(.share(source: stage, destination: "/stage"))
            c.process.capabilities = .init(capabilities: [.sysAdmin, .mknod, .dacOverride])
            c.process.arguments = ["/tool/loop-manager", "serve"]
        }
    }

    private func runManager(_ arguments: [String], owner: String) async throws -> String {
        guard let pod = pods[owner] else { throw Failure("unknown management VM") }
        let out = LogTail()
        let err = LogTail()
        let process = try await pod.execInContainer(managerID, processID: "loop-" + UUID().uuidString) {
            $0.arguments = ["/tool/loop-manager"] + arguments
            $0.stdout = out
            $0.stderr = err
        }
        do {
            try await process.start()
            let result = try await process.wait(timeoutInSeconds: 10)
            try await process.delete()
            try require(
                result.exitCode == 0, "loop manager: " + String(decoding: err.snapshot.0.suffix(1024), as: UTF8.self))
            return String(decoding: out.snapshot.0, as: UTF8.self).trimmingCharacters(in: .newlines)
        } catch {
            try? await process.kill(.kill)
            _ = try? await process.wait(timeoutInSeconds: 3)
            try? await process.delete()
            throw error
        }
    }

    func slot(for token: String, owner: String) async throws -> Int {
        if let slot = slots[token] { return slot }
        let text = try await runManager(["attach", token], owner: owner)
        guard let slot = Int(text), slot >= 0, text == String(slot) else { throw Failure("invalid loop slot") }
        slots[token] = slot
        return slot
    }

    func detach(_ token: String, id: String, owner: String) async throws {
        // An interrupted attach may already have bound the file. The helper
        // recovers its slot only if both the backing inode and token match.
        let index = try await slot(for: token, owner: owner)
        _ = try await runManager(["detach", token, String(index)], owner: owner)
        replacementDevices[owner]?.forget(id)
        slots.removeValue(forKey: token)
        retained.remove(token)
    }

    func replace(_ request: Request) async throws -> Reply {
        #if DOCKAIR_POD_RESTART_API
            guard !stopping, !replacementDevices.isEmpty, let stage = plan.replacementDir else {
                throw Failure("live replacement was not enabled for this generation or the pod is stopping")
            }
            guard let name = request.member, let previous = members[name],
                let devices = replacementDevices[plan.owner(of: previous)],
                let updated = request.replacement, updated.name == name, let token = request.incarnation,
                let expected = request.expectedIncarnation, validIncarnation(expected), validIncarnation(token),
                expected != token, token != initialIncarnation
            else { throw Failure("invalid member replacement") }
            let follower = request.op == "replace-follower"
            if follower {
                try require(
                    plan.deferMemberStart == true && plan.projectManagerRoots != nil
                        && name != plan.owner(of: previous) && updated.namespaceOwner == previous.namespaceOwner
                        && (updated.networkAttachments ?? []).isEmpty && (updated.ports ?? []).isEmpty,
                    "only an existing Engine namespace follower can be replaced")
                if staleFollowers.contains(name) || request.expectedOwnerIncarnation != nil {
                    guard let ownerPin = request.expectedOwnerIncarnation,
                        ownerPin == states[plan.owner(of: previous)]?.incarnation
                    else { throw Failure("follower replacement must select the current namespace owner incarnation") }
                }
            } else {
                try require(plan.projectNetworks == nil && name == plan.members[0].name, "expected loopback provider")
            }
            if let pending {
                try require(
                    pending.op == request.op && pending.name == name && pending.expected == expected
                        && pending.token == token,
                    "member replacement in progress")
                return await pending.task.value
            }
            if lastCommitted[name]?.expected == expected && lastCommitted[name]?.token == token
                && states[name]?.incarnation == token
            {
                return status()
            }
            let old = try resolve(name, pin: expected)
            if follower {
                try require(
                    memberTransitions[name] == nil && ["created", "exited"].contains(states[name]?.state ?? ""),
                    "stop the previous follower before replacing it")
            } else {
                try checkRunning(name, target: old)
            }
            try require(
                !retained.contains(token) && !usedIncarnations.contains(token), "replacement incarnation already used")
            try Configuration.validateProcess(updated)
            if !follower {
                try require(
                    updated.namespaceOwner == nil && updated.networkAttachments == nil && updated.ports == nil
                        && updated.initProcess != true && updated.sysPtrace != true
                        && updated.seccompUnconfined != true,
                    "Engine member options are unsupported during loopback provider replacement")
            }
            if follower {
                try plan.validateFollowerReplacement(
                    updated, previous: previous, active: Array(members.values), work: work)
            } else {
                try require(previous.mounts == updated.mounts, "provider mount topology changed")
            }
            let path = stage + "/" + token + ".ext4"
            try require(
                updated.rootfs == path && (try ownedFile(path)) == path
                    && (try metadata(path)).st_mode & 0o777 == 0o600, "expected a distinct private staged image")
            let oldState = states[name]!
            let directoryGrants =
                follower && lastOwnerFollowers[plan.owner(of: previous)] != nil
                ? try restoredFollowerGrants(previous: previous, updated: updated, id: old) : nil
            // Reserve the transition without yielding the actor. Any previous
            // process observer may still receive its exit, but may no longer act on it.
            states[name]?.state = "replacing"
            observers.removeValue(forKey: name)
            retained.insert(token)
            usedIncarnations.insert(token)
            do { try persistStatus() } catch {
                states[name] = oldState
                retained.remove(token)
                if oldState.state == "running" { observe(previous) }
                throw error
            }
            let task = Task {
                if follower {
                    return await replaceStoppedFollower(
                        previous: previous, updated: updated, oldState: oldState, old: old, token: token,
                        devices: devices, directoryGrants: directoryGrants)
                }
                return await swap(
                    previous: previous, updated: updated, oldState: oldState, old: old, token: token, devices: devices)
            }
            pending = (request.op, name, expected, token, task)
            let answer = await task.value
            if pending?.task == task { pending = nil }
            return answer
        #else
            throw Failure("live replacement requires the opt-in supervisor")
        #endif
    }

    #if DOCKAIR_POD_RESTART_API
        private func swap(
            previous: Configuration.Member, updated: Configuration.Member, oldState: MemberState, old: String,
            token: String, devices: ReplacementDevices
        ) async -> Reply {
            let name = previous.name
            let candidate = Self.deviceID("provider-" + token, podID: plan.id)
            let logs = Self.newLogs()
            var prepared = false
            var oldQuiescing = false
            var oldPrepared = false
            var attemptedStart = false
            var started = false
            var privateDev = false
            do {
                let index = try await slot(for: token, owner: plan.id)
                devices.attach(id: candidate, path: updated.rootfs, slot: index)
                try await devices.createDeviceDirectory(candidate)
                privateDev = true
                try await register(updated, id: candidate, logs: logs)
                prepared = true
                oldQuiescing = true
                // Do not force-kill a provider on the normal update path. Only
                // a confirmed exit allows the candidate to use its writable volume.
                try await pod.killContainer(old, signal: .term)
                _ = try await pod.waitContainer(old, timeoutInSeconds: 20)
                try await pod.prepareExitedContainerForRestart(old)
                oldPrepared = true
                attemptedStart = true
                try await pod.startContainer(candidate)
                started = true
                try await pod.confirmPodMemberRunning(candidate)
            } catch {
                let failure = String(describing: error)
                var cleanup: [String] = []
                var safeToRestart = !attemptedStart
                do {
                    if started {
                        // Startup verification can fail even after a successful
                        // RPC. Require exit, bundle cleanup and unmount before rollback.
                        try? await pod.killContainer(candidate, signal: .kill)
                        _ = try await pod.waitContainer(candidate, timeoutInSeconds: 5)
                        try await pod.prepareExitedContainerForRestart(candidate)
                    }
                    if prepared {
                        try await pod.discardPreparedPodMember(candidate, attemptedStart: attemptedStart && !started)
                    }
                    safeToRestart = true
                    if privateDev { try await devices.releaseDeviceDirectory(candidate) }
                    try await detach(token, id: candidate, owner: plan.id)
                } catch { cleanup.append("candidate cleanup: " + String(describing: error)) }
                do {
                    try require(safeToRestart, "candidate shutdown unconfirmed")
                    if oldPrepared { try await pod.startContainer(old) }
                    if oldQuiescing { try await pod.confirmPodMemberRunning(old) }
                    states[name] = oldState
                    observe(previous)
                } catch {
                    cleanup.append("previous provider recovery: " + String(describing: error))
                    states[name]?.state = "error"
                    states[name]?.error = cleanup.joined(separator: "; ")
                }
                var result = status()
                result.ok = false
                result.error = ([failure] + cleanup).joined(separator: "; ")
                do { try persistStatus() } catch { result.error! += "; status receipt: " + String(describing: error) }
                return result
            }

            members[name] = updated
            physical[name] = candidate
            streams[name] = logs
            states[name] = MemberState(state: "running", incarnation: token)
            lastCommitted[name] = (oldState.incarnation, token)
            observe(updated)
            // Once the new process is live, retiring the old device is a
            // separate cleanup. Its file stays pinned if any step is uncertain.
            do {
                try await pod.discardPreparedPodMember(old, attemptedStart: false)
                try await devices.releaseDeviceDirectory(old)
                if oldState.incarnation != initialIncarnation {
                    try await detach(oldState.incarnation, id: old, owner: plan.id)
                }
            } catch { states[name]?.error = "retired provider cleanup: " + String(describing: error) }
            do { try persistStatus() } catch {
                var answer = status()
                answer.ok = false
                answer.error = "provider committed, status receipt failed: " + String(describing: error)
                return answer
            }
            return status()
        }
    #endif
}
