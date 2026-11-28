import Containerization
import Foundation

enum FollowerRetirement {
    case resetExited, discard, releaseDevices, detach
}

extension Supervisor {
    func changeFollower(_ request: Request) async throws -> Reply {
        #if DOCKAIR_POD_RESTART_API
            guard !stopping, plan.deferMemberStart == true, let stage = plan.replacementDir,
                let name = request.member, let expected = request.expectedIncarnation, validIncarnation(expected)
            else { throw Failure("invalid live follower request") }
            let adding = request.op == "add-follower"
            let token = adding ? request.incarnation : expected
            guard let token, validIncarnation(token),
                token != initialIncarnation
                    || (!adding && (staleFollowers.contains(name) || retiredFollowers[name] == token))
            else {
                throw Failure("invalid follower incarnation")
            }
            if let pending {
                try require(
                    pending.op == request.op && pending.name == name && pending.expected == expected
                        && pending.token == token, "another follower transition is in progress")
                return await pending.task.value
            }
            let task: Task<Reply, Never>
            if adding {
                guard let member = request.replacement, member.name == name,
                    let owner = member.namespaceOwner, let devices = replacementDevices[owner],
                    states[owner]?.incarnation == expected, states[owner]?.state == "running"
                else { throw Failure("follower requires its original running namespace owner") }
                if addedFollowers.contains(name) && states[name]?.incarnation == token && retirement[name] == nil {
                    return status()
                }
                try require(
                    members[name] == nil && members.count < 32 && !usedIncarnations.contains(token),
                    "follower name, capacity or incarnation is unavailable")
                try plan.validateAddedFollower(member, addedOwner: addedOwners.contains(owner) ? members[owner] : nil)
                let path = stage + "/" + token + ".ext4"
                try require(
                    member.rootfs == path && (try ownedFile(path)) == path
                        && (try metadata(path)).st_mode & 0o777 == 0o600, "expected a distinct private follower root")
                usedIncarnations.insert(token)
                retained.insert(token)
                do { try persistStatus() } catch {
                    retained.remove(token)
                    throw error
                }
                task = Task {
                    do {
                        let (id, logs) = try await prepareFollowerRoot(member, token: token, devices: devices)
                        members[name] = member
                        physical[name] = id
                        streams[name] = logs
                        states[name] = MemberState(state: "created", incarnation: token)
                        addedFollowers.insert(name)
                        retiredFollowers.removeValue(forKey: name)
                        try persistStatus()
                        return status()
                    } catch {
                        try? persistStatus()
                        return Reply(error: error)
                    }
                }
            } else {
                if members[name] == nil && retiredFollowers[name] == token { return status() }
                guard addedFollowers.contains(name) || staleFollowers.contains(name),
                    let member = members[name], let owner = member.namespaceOwner,
                    let state = states[name], state.incarnation == token, let id = physical[name],
                    let devices = replacementDevices[owner], let pod = pods[owner], memberTransitions[name] == nil
                else { throw Failure("only the enrolled follower incarnation can be removed") }
                if retirement[name] == nil {
                    try require(
                        state.state == "created" || state.state == "exited", "stop the follower before removing it")
                    retirement[name] = state.state == "exited" ? .resetExited : .discard
                    states[name]?.state = "removing"
                    observers.removeValue(forKey: name)
                }
                task = Task {
                    do {
                        // Keep the member and disk visible until every release is acknowledged. A lost
                        // reply can resume at the first unfinished operation using the same incarnation.
                        if staleFollowers.contains(name) {
                            // The retired VM held these devices. It was confirmed stopped before
                            // the owner replacement committed and made this container stale.
                            retained.remove(token)
                            staleFollowers.remove(name)
                        } else {
                            if retirement[name] == .resetExited {
                                try await pod.prepareExitedContainerForRestart(id)
                                retirement[name] = .discard
                            }
                            if retirement[name] == .discard {
                                try await pod.discardPreparedPodMember(id, attemptedStart: false)
                                retirement[name] = .releaseDevices
                            }
                            if retirement[name] == .releaseDevices {
                                try await devices.releaseDeviceDirectory(id)
                                retirement[name] = .detach
                            }
                            try await detach(token, id: id, owner: owner)
                        }
                        followerStorage.removeValue(forKey: id)
                        members.removeValue(forKey: name)
                        physical.removeValue(forKey: name)
                        streams.removeValue(forKey: name)
                        states.removeValue(forKey: name)
                        lastCommitted.removeValue(forKey: name)
                        retirement.removeValue(forKey: name)
                        addedFollowers.remove(name)
                        retiredFollowers[name] = token
                        try persistStatus()
                        return status()
                    } catch {
                        states[name]?.error = String(describing: error)
                        try? persistStatus()
                        return Reply(error: error)
                    }
                }
            }
            pending = (request.op, name, expected, token, task)
            let answer = await task.value
            if pending?.task == task { pending = nil }
            return answer
        #else
            throw Failure("live follower enrollment requires the opt-in supervisor")
        #endif
    }
}
