import Containerization
import Darwin
import Foundation

extension Supervisor {
    /// The running supervisor pins the generation, guest disks and endpoint leases for
    /// each newly created VM. A retried request must name the exact same incarnation.
    func changeOwner(_ request: Request) async throws -> Reply {
        #if DOCKAIR_POD_RESTART_API
            let adding = request.op == "add-owner"
            guard !stopping, let template = ownerTemplate, let name = request.member,
                Configuration.validID(name), name != plan.id, let expected = request.expectedIncarnation,
                let token = adding ? request.incarnation : expected, validIncarnation(token),
                token != initialIncarnation,
                !adding || expected == initialIncarnation
            else { throw Failure("invalid owner enrollment identity") }
            if let pending {
                try require(
                    pending.op == request.op && pending.name == name && pending.token == token
                        && pending.expected == expected, "another membership transition is in progress")
                return await pending.task.value
            }
            let task: Task<Reply, Never>
            if adding {
                if addedOwners.contains(name), states[name]?.incarnation == token { return status() }
                guard let member = request.replacement, member.name == name && member.namespaceOwner == name,
                    members[name] == nil && members.count < 32
                else { throw Failure("owner name or capacity is unavailable") }
                // A failed rollback can leave this one VM or its DNS updates outstanding.
                // Complete that rollback on retry before releasing the staged disks.
                if let staged = stagingOwners[name] {
                    try require(staged == token, "a different owner incarnation is being cleaned up")
                    task = Task {
                        do {
                            try await discardOwner(name, token: token)
                            return Reply(error: Failure("previous owner creation rolled back"))
                        } catch { return Reply(error: error) }
                    }
                } else {
                    try require(!usedIncarnations.contains(token), "owner incarnation is unavailable")
                    try Configuration.validateProcess(member)
                    let managed = member.supportsOwnerManager
                    try plan.validateOwnerMounts(member, active: Array(members.values), work: work, managed: managed)
                    try checkAttachedVolumes(member)
                    try verifyOwnerDisks(member, template: template, token: token)
                    usedIncarnations.insert(token)
                    retained.insert(token)
                    stagingOwners[name] = token
                    do { try persistStatus() } catch {
                        stagingOwners.removeValue(forKey: name)
                        retained.remove(token)
                        throw error
                    }
                    task = Task {
                        do {
                            try await addOwner(member, token: token, managed: managed)
                        } catch {
                            let failure = error
                            do { try await discardOwner(name, token: token) } catch {
                                return Reply(error: Failure("\(failure); new VM cleanup: \(error)"))
                            }
                            return Reply(error: failure)
                        }
                        do { try persistStatus() } catch { return Reply(error: error) }
                        return status()
                    }
                }
            } else {
                if members[name] == nil && retiredOwners[name] == token { return status() }
                guard addedOwners.contains(name), let state = states[name], state.incarnation == token,
                    ["created", "exited", "removing", "error"].contains(state.state), memberTransitions[name] == nil,
                    !members.values.contains(where: { $0.name != name && plan.owner(of: $0) == name })
                else { throw Failure("remove an enrolled owner only after stopping it and removing its followers") }
                states[name]?.state = "removing"
                observers.removeValue(forKey: name)
                task = Task {
                    do {
                        try await discardOwner(name, token: token)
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
            throw Failure("live owner enrollment requires the opt-in supervisor")
        #endif
    }

    #if DOCKAIR_POD_RESTART_API
        func checkAttachedVolumes(_ member: Configuration.Member) throws {
            let others = Set(attachedVolumes.filter { $0.key != member.name }.values.flatMap { $0 })
            for mount in member.mounts {
                if mount.kind == .ext4 {
                    try require(!others.contains(mount.source), "volume is still attached to another namespace VM")
                } else {
                    try require(
                        !others.contains { $0.hasPrefix(mount.source + "/") },
                        "owner directory exposes an attached volume")
                }
            }
        }

        func verifyOwnerDisks(_ member: Configuration.Member, template: String, token: String) throws {
            func verify(_ path: String) throws {
                try require(
                    try ownedFile(path) == path && metadata(path).st_mode & 0o777 == 0o600,
                    "expected a private staged owner disk")
            }
            try require(member.rootfs == work + "/replacements/" + token + ".ext4", "unexpected owner root path")
            try verify(member.rootfs)
            for service in ["init", "dns", "manager"] {
                let path = work + "/owner-" + service + "-" + token + ".ext4"
                try verify(path)
                try require(
                    FileManager.default.contentsEqual(atPath: template, andPath: path),
                    "new VM boot and system service disks must be pristine init clones")
            }
            let volumes = member.mounts.filter { $0.kind == .ext4 }
            if !volumes.isEmpty {
                struct GenerationOwner: Decodable {
                    let state: String
                    let generation: String
                }
                let owner = try JSONDecoder().decode(
                    GenerationOwner.self,
                    from: Data(contentsOf: URL(fileURLWithPath: try ownedFile(work + "/owner.json"))))
                try require(
                    owner.generation == initialIncarnation && (owner.state as NSString).lastPathComponent == plan.id,
                    "unexpected volume owner")
                let directory = try privateDirectory(owner.state + "/volumes")
                for mount in volumes {
                    try require(
                        (mount.source as NSString).deletingLastPathComponent == directory
                            && (mount.source as NSString).pathExtension == "ext4",
                        "owner volume is outside this project")
                }
            }
        }

        func addOwner(
            _ member: Configuration.Member, token: String, managed: Bool, retry: Bool = false,
            followers: [Configuration.Member] = [], replacing: OwnerSwap? = nil
        ) async throws {
            let name = member.name
            guard let oldDNS = project?.dnsTables() else { throw Failure("missing project networks") }
            try project!.attachOwner(member)
            let disks = ([member] + followers).flatMap(\.mounts).filter { $0.kind == .ext4 }
            attachedVolumes[name] = Set(disks.map(\.source))
            for (index, source) in Set(disks.map(\.source)).sorted().enumerated() {
                volumeNames[source] = "owner-" + token + "-volume-" + String(index)
            }
            let suffix = retry ? "-" + UUID().uuidString : ""
            let log = URL(fileURLWithPath: work + "/owner-kernel-" + token + suffix + ".log")
            let fd = Darwin.open(log.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw posix("create private owner VM log") }
            Darwin.close(fd)
            let vmID = "_owner-" + token
            let id = "service-" + token
            let devices = managed ? ReplacementDevices(podID: vmID) : nil
            let (pod, vm) = try Self.makePod(
                id: vmID, plan: plan, initfs: work + "/owner-init-" + token + ".ext4",
                mounts: disks, volumeNames: volumeNames, devices: devices, interfaces: project!.interfaces[name]!,
                bootLog: log)
            pods[name] = pod
            ownerVMs[name] = vm
            replacementDevices[name] = devices
            let logs = Self.newLogs()
            try await register(member, id: id, logs: logs)
            try replacing?.storage.verify(member)
            for follower in followers { try verifyFollowerStorage(follower) }
            try await bootOwner(
                name, workload: [member], ids: [name: id], dnsRoot: work + "/owner-dns-" + token + ".ext4",
                managerRoot: work + "/owner-manager-" + token + ".ext4")
            try replacing?.storage.verify(member)
            for follower in followers { try verifyFollowerStorage(follower) }
            updatingOwnerDNS.insert(name)
            try await refreshProjectDNS(from: oldDNS, to: project!.dnsTables())
            members[name] = member
            streams[name] = logs
            physical[name] = id
            states[name] = MemberState(state: "created", incarnation: token)
            stagingOwners.removeValue(forKey: name)
            addedOwners.insert(name)
            retiredOwners.removeValue(forKey: name)
            // Publish the new owner and the old bindings in the same actor turn. A
            // status request recovering a lost control reply sees a complete group.
            if let replacing {
                staleFollowers.formUnion(replacing.followers.keys)
                lastOwnerFollowers[name] = replacing.followers
                lastCommitted[name] = (replacing.expected, replacing.token)
                if replacing.expected != initialIncarnation { retained.remove(replacing.expected) }
                ownerSwap = nil
            }
        }

        func detachOwnerResources(_ name: String, token: String) async throws {
            if updatingOwnerDNS.contains(name), let project {
                try await refreshProjectDNS(from: project.dnsTables(), to: project.dnsTables(excluding: name))
                updatingOwnerDNS.remove(name)
            }
            stopPublishers(for: name)
            try await stopOwnerVM(name)
            try project?.detachOwner(name)
            attachedVolumes.removeValue(forKey: name)
            pods.removeValue(forKey: name)
            ownerVMs.removeValue(forKey: name)
            replacementDevices.removeValue(forKey: name)
            volumeNames = volumeNames.filter { !$0.value.hasPrefix("owner-" + token + "-volume-") }
        }

        private func discardOwner(_ name: String, token: String) async throws {
            try await detachOwnerResources(name, token: token)
            members.removeValue(forKey: name)
            streams.removeValue(forKey: name)
            states.removeValue(forKey: name)
            physical.removeValue(forKey: name)
            stagingOwners.removeValue(forKey: name)
            if addedOwners.remove(name) != nil { retiredOwners[name] = token }
            lastOwnerFollowers.removeValue(forKey: name)
            lastCommitted.removeValue(forKey: name)
            retained.remove(token)
            try persistStatus()
        }
    #endif
}

extension Configuration.Member {
    var supportsOwnerManager: Bool {
        !mounts.contains { attachment in
            ["/dev", "/proc", "/sys"].contains {
                attachment.destination == $0 || attachment.destination.hasPrefix($0 + "/")
            }
        }
    }
}
