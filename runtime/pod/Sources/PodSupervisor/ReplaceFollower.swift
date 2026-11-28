import Containerization
import Foundation

#if DOCKAIR_POD_RESTART_API
    extension Supervisor {
        func prepareFollowerRoot(
            _ member: Configuration.Member, token: String, devices: ReplacementDevices,
            directoryGrants: [Configuration.Attachment]? = nil
        ) async throws -> (id: String, logs: (LogTail, LogTail)) {
            let owner = plan.owner(of: member)
            let candidate = "follower-" + token
            let logs = Self.newLogs()
            var deviceDirectory = false
            do {
                let index = try await slot(for: token, owner: owner)
                devices.attach(
                    id: candidate, path: member.rootfs, slot: index, mounts: directoryGrants ?? member.mounts)
                try await devices.createDeviceDirectory(candidate)
                deviceDirectory = true
                try await register(member, id: candidate, logs: logs)
                return (candidate, logs)
            } catch {
                let failure = error
                do {
                    try await devices.releaseVirtioFS(id: candidate)
                    if deviceDirectory { try await devices.releaseDeviceDirectory(candidate) }
                    try await detach(token, id: candidate, owner: owner)
                } catch { throw Failure("\(failure); candidate cleanup: \(error)") }
                throw failure
            }
        }

        /// A replacement VM exports only its new owner's boot directories. Restore inherited
        /// follower binds as private grants with the recorded inode and access.
        func restoredFollowerGrants(
            previous: Configuration.Member, updated: Configuration.Member, id: String
        ) throws -> [Configuration.Attachment] {
            try verifyFollowerStorage(previous)
            return try updated.mounts.map { mount in
                guard mount.kind == .directory && mount.directoryIdentity == nil else { return mount }
                guard previous.mounts.contains(mount), let identity = followerStorage[id]?.directories[mount.source]
                else { throw Failure("missing original follower directory grant") }
                return .init(
                    kind: .directory, source: mount.source, destination: mount.destination,
                    readOnly: mount.readOnly, directoryIdentity: identity)
            }
        }

        /// Docker already stopped the old follower. Prepare the new root on the selected
        /// owner's VM and wait for the new container's explicit start request.
        func replaceStoppedFollower(
            previous: Configuration.Member, updated: Configuration.Member, oldState: MemberState, old: String,
            token: String, devices: ReplacementDevices, directoryGrants: [Configuration.Attachment]?
        ) async -> Reply {
            let name = previous.name
            let owner = plan.owner(of: previous)
            let pod = pods[owner]!
            let candidate: String
            let logs: (LogTail, LogTail)
            do {
                (candidate, logs) = try await prepareFollowerRoot(
                    updated, token: token, devices: devices, directoryGrants: directoryGrants)
            } catch {
                states[name] = oldState
                var result = status()
                result.ok = false
                result.error = String(describing: error)
                do { try persistStatus() } catch { result.error! += "; status receipt: " + String(describing: error) }
                return result
            }

            // The replacement owns a registered, private root. Retire the previous member
            // without signalling the namespace owner or changing its mounts, ports, or process.
            members[name] = updated
            physical[name] = candidate
            streams[name] = logs
            states[name] = MemberState(state: "created", incarnation: token)
            lastCommitted[name] = (oldState.incarnation, token)
            followerStorage.removeValue(forKey: old)
            if staleFollowers.remove(name) != nil {
                // The previous VM's confirmed shutdown already released its devices and bundle.
                retained.remove(oldState.incarnation)
                // This successor was hotplugged into the new owner VM. Docker can now
                // detach it completely, including when its predecessor was a boot member.
                addedFollowers.insert(name)
            } else {
                do {
                    // The stopped workload has no users of its old per-incarnation grants.
                    // Withdraw those independently of old OCI bundle or disk cleanup.
                    try await devices.releaseVirtioFS(id: old)
                    if oldState.state == "exited" { try await pod.prepareExitedContainerForRestart(old) }
                    try await pod.discardPreparedPodMember(old, attemptedStart: false)
                    try await devices.releaseDeviceDirectory(old)
                    if oldState.incarnation != initialIncarnation {
                        try await detach(oldState.incarnation, id: old, owner: owner)
                    }
                } catch { states[name]?.error = "retired follower cleanup: " + String(describing: error) }
            }
            do { try persistStatus() } catch {
                var result = status()
                result.ok = false
                result.error = "follower committed, status receipt failed: " + String(describing: error)
                return result
            }
            return status()
        }
    }
#endif
