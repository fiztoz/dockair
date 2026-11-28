import Containerization
import Foundation

extension Supervisor {
    enum MemberAction {
        case start
        case stop(Signal, Int64)
    }

    /// Two Engine connections can mutate one member concurrently. The SDK
    /// suspends while starting its init process, so actor isolation alone
    /// doesn't prevent a second start from observing the old state.
    func changeMember(
        _ name: String, action: MemberAction, incarnation: String? = nil, restarting revision: UUID? = nil,
        nextDelay: Duration = .milliseconds(100)
    ) async throws -> Bool {
        try require(plan.deferMemberStart == true, "this generation does not support individual member lifecycle")
        while true {
            if let transition = memberTransitions[name] {
                _ = await transition.result
                continue
            }
            if let replacement = pending, replacement.name == name {
                _ = await replacement.task.value
                if pending?.task == replacement.task { pending = nil }
                continue
            }
            break
        }
        try require(!stopping, "the project is stopping")
        _ = try resolve(name, pin: incarnation)
        if let swap = ownerSwap, swap.candidate.name == name || swap.followers[name] != nil {
            throw Failure("namespace owner replacement is in progress")
        }
        if case .start = action, staleFollowers.contains(name) {
            throw Failure("recreate the follower against the current namespace owner before starting it")
        }
        if let revision, observers[name] != revision { return false }
        let task = Task {
            defer { memberTransitions.removeValue(forKey: name) }
            switch action {
            case .start:
                return try await startMember(name, automatic: revision != nil, nextDelay: nextDelay)
            case .stop(let signal, let timeout):
                return try await stopMember(name, signal: signal, timeout: timeout)
            }
        }
        memberTransitions[name] = task
        return try await task.value
    }

    private func startMember(_ name: String, automatic: Bool, nextDelay: Duration) async throws -> Bool {
        guard let member = members[name], let state = states[name], let id = physical[name],
            let pod = pods[plan.owner(of: member)]
        else { throw Failure("unknown member") }
        if state.state == "running" { return false }
        try require(
            ["created", "exited", "restarting"].contains(state.state), "member cannot start in state " + state.state)
        let owner = plan.owner(of: member)
        try require(
            name == owner || states[owner]?.state == "running", "network namespace owner " + owner + " is not running")
        for mount in member.mounts where mount.directoryIdentity != nil {
            try mount.verifyDirectoryIdentity()
        }

        // Acquire every requested port before changing the workload or its
        // disk. A bind conflict leaves the same ID ready for a later retry.
        if publishers[name] == nil { try startPublishers(for: member) }
        observers.removeValue(forKey: name)
        states[name]?.state = "starting"
        do {
            if state.state != "created" {
                #if DOCKAIR_POD_RESTART_API
                    try await pod.prepareExitedContainerForRestart(id)
                #else
                    throw Failure("restarting an exited member requires the opt-in supervisor build")
                #endif
            }
            try await pod.startContainer(id)
        } catch {
            stopPublishers(for: name)
            // A failed start can leave a partially created OCI bundle. Keep
            // this member inspectable until teardown instead of starting a
            // second init against a root whose state is unknown.
            states[name]?.state = "error"
            states[name]?.error = String(describing: error)
            throw error
        }
        states[name]?.state = "running"
        states[name]?.exitCode = nil
        states[name]?.error = nil
        if automatic { states[name]?.restartCount += 1 }
        observe(member, restartDelay: nextDelay)
        return true
    }

    private func stopMember(_ name: String, signal: Signal, timeout: Int64) async throws -> Bool {
        guard let member = members[name], let state = states[name], let id = physical[name],
            let pod = pods[plan.owner(of: member)]
        else { throw Failure("unknown member") }
        try await drainHealthExecs(name)
        if state.state == "created" || state.state == "exited" { return false }
        if state.state == "restarting" {
            // The previous init has exited. Suppress its scheduled restart.
            observers.removeValue(forKey: name)
            states[name]?.state = "exited"
            stopPublishers(for: name)
            return true
        }
        try require(state.state == "running", "member cannot stop in state " + state.state)
        manualStops.insert(name)
        defer { manualStops.remove(name) }
        // The init can already have exited while its observer is draining
        // stdout. Use the observed exit as proof, including for a failed
        // signal delivery or a process that exits on its own.
        try? await pod.killContainer(id, signal: signal)
        if try await waitForExit(name, seconds: timeout) { return true }
        if signal != .kill { try? await pod.killContainer(id, signal: .kill) }
        try require(try await waitForExit(name, seconds: 10), "member did not exit after SIGKILL")
        return true
    }

    private func waitForExit(_ name: String, seconds: Int64) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while states[name]?.state == "running" && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        return states[name]?.state == "exited"
    }
}
