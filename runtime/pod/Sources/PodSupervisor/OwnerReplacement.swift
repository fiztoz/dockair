import Containerization
import Darwin
import Foundation

/// Keep access to the actual VM when LinuxPod.create or LinuxPod.stop fails
/// after VZ has already acted. Only a stopped VM can release its network leases.
final class OwnerVM: VirtualMachineManager, @unchecked Sendable {
    private let manager: VZVirtualMachineManager
    private let lock = NSLock()
    private var instance: (any VirtualMachineInstance)?

    init(_ manager: VZVirtualMachineManager) { self.manager = manager }

    func create(config: some VMCreationConfig) throws -> any VirtualMachineInstance {
        let vm = try manager.create(config: config)
        lock.withLock { instance = vm }
        return vm
    }

    func ensureStopped() async throws {
        guard let vm = lock.withLock({ instance }) else { return }
        if vm.state == .running { try await vm.stop() }
        try require(vm.state == .stopped, "owner VM shutdown is unconfirmed")
    }

    func syncDisks() async throws {
        guard let vm = lock.withLock({ instance }), vm.state == .running else {
            throw Failure("cannot flush the retiring namespace VM")
        }
        let agent = try await vm.dialAgent()
        do {
            try await agent.sync()
            try await agent.close()
        } catch {
            try? await agent.close()
            throw error
        }
    }
}

struct OwnerSwap {
    enum Phase { case syncPrevious, detachPrevious, boot, cleanCandidate }
    let previous: Configuration.Member
    let candidate: Configuration.Member
    let expected: String
    let token: String
    let followers: [String: String]
    let storage: MemberStorageIdentity
    let disks: [String: OwnerDiskIdentity]
    var phase = Phase.detachPrevious
}

struct OwnerDiskIdentity: Equatable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) throws {
        try require(
            info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o777 == 0o600 && info.st_nlink == 1
                && info.st_uid == geteuid(), "expected a private owner disk")
        device = info.st_dev
        inode = info.st_ino
    }
}

/// Keep the backing identities the member actually received. Paths alone cannot distinguish
/// an original bind or writable disk from a replacement installed under the same name.
struct MemberStorageIdentity: Equatable {
    let root: OwnerDiskIdentity
    var volumes: [String: OwnerDiskIdentity] = [:]
    var directories: [String: [UInt64]] = [:]

    init(_ member: Configuration.Member) throws {
        try require(try ownedFile(member.rootfs) == member.rootfs, "unexpected member root path")
        root = try OwnerDiskIdentity(metadata(member.rootfs))
        for mount in member.mounts {
            try require(try canonical(mount.source) == mount.source, "unexpected member mount source")
            let info = try metadata(mount.source)
            switch mount.kind {
            case .ext4:
                volumes[mount.source] = try OwnerDiskIdentity(info)
            case .directory:
                try require(info.st_mode & S_IFMT == S_IFDIR, "expected a directory mount source")
                if mount.directoryIdentity != nil { try mount.verifyDirectoryIdentity() }
                directories[mount.source] = [UInt64(UInt32(bitPattern: info.st_dev)), info.st_ino]
            }
        }
    }

    func verify(_ member: Configuration.Member) throws {
        try require(try MemberStorageIdentity(member) == self, "member storage changed identity: " + member.name)
    }
}

extension Supervisor {
    func replaceOwner(_ request: Request) async throws -> Reply {
        #if DOCKAIR_POD_RESTART_API
            guard !stopping, let template = ownerTemplate, let networks = plan.projectNetworks,
                let name = request.member, let candidate = request.replacement, candidate.name == name,
                candidate.namespaceOwner == name, let expected = request.expectedIncarnation,
                let token = request.incarnation, validIncarnation(expected), validIncarnation(token),
                expected != token, token != initialIncarnation
            else { throw Failure("invalid owner replacement identity") }
            let followers = request.expectedFollowers ?? [:]
            if let swap = ownerSwap {
                try require(
                    swap.expected == expected && swap.token == token && swap.candidate == candidate
                        && swap.followers == followers,
                    "a different owner replacement is in progress")
            }
            if lastCommitted[name]?.expected == expected && lastCommitted[name]?.token == token
                && states[name]?.incarnation == token
            {
                try require(
                    members[name] == candidate && lastOwnerFollowers[name] == followers, "committed owner group differs"
                )
                try persistStatus()
                return status()
            }
            if let pending {
                try require(
                    pending.op == request.op && pending.name == name && pending.expected == expected
                        && pending.token == token, "another membership transition is in progress")
                return await pending.task.value
            }
            if ownerSwap == nil {
                guard let previous = members[name], let state = states[name], state.incarnation == expected,
                    plan.owner(of: previous) == name, memberTransitions[name] == nil, executing[name] == nil,
                    ["created", "exited"].contains(state.state), stagingOwners.isEmpty
                else { throw Failure("stop the namespace owner before replacing it") }
                let roster = members.values.filter { $0.name != name && plan.owner(of: $0) == name }
                try require(Set(followers.keys) == Set(roster.map(\.name)), "namespace follower roster changed")
                try require(
                    roster.isEmpty || (replacementDevices[name] != nil && candidate.supportsOwnerManager),
                    "namespace followers require a managed replacement VM")
                for follower in roster {
                    guard let state = states[follower.name], state.incarnation == followers[follower.name],
                        ["created", "exited"].contains(state.state), memberTransitions[follower.name] == nil,
                        retirement[follower.name] == nil, executing[follower.name] == nil
                    else { throw Failure("stop the original namespace follower before replacement: " + follower.name) }
                    try verifyFollowerStorage(follower)
                }
                try require(!usedIncarnations.contains(token), "owner replacement incarnation already used")
                try Configuration.validateProcess(candidate)
                try candidate.validateOwnerNetwork(names: Set(networks))
                try plan.validateOwnerMounts(
                    candidate, active: members.values.filter { $0.name != name }, work: work,
                    managed: candidate.supportsOwnerManager)
                try checkAttachedVolumes(candidate)
                try verifyOwnerDisks(candidate, template: template, token: token)
                let paths =
                    [candidate.rootfs]
                    + ["init", "dns", "manager"].map { work + "/owner-" + $0 + "-" + token + ".ext4" }
                let disks = try Dictionary(
                    uniqueKeysWithValues: paths.map { ($0, try OwnerDiskIdentity(metadata($0))) })
                ownerSwap = OwnerSwap(
                    previous: previous, candidate: candidate, expected: expected, token: token,
                    followers: followers, storage: try MemberStorageIdentity(candidate), disks: disks,
                    phase: followers.isEmpty ? .detachPrevious : .syncPrevious)
                states[name]?.state = "replacing"
                observers.removeValue(forKey: name)
                for follower in followers.keys { observers.removeValue(forKey: follower) }
                retained.insert(token)
                usedIncarnations.insert(token)
                do { try persistStatus() } catch {
                    ownerSwap = nil
                    states[name] = state
                    retained.remove(token)
                    usedIncarnations.remove(token)
                    throw error
                }
            }
            let task = Task {
                do {
                    try await advanceOwnerSwap(template: template)
                    return status()
                } catch {
                    if ownerSwap != nil { states[name]?.error = String(describing: error) }
                    try? persistStatus()
                    return Reply(error: error)
                }
            }
            pending = (request.op, name, expected, token, task)
            let answer = await task.value
            if pending?.task == task { pending = nil }
            return answer
        #else
            throw Failure("live owner replacement requires the opt-in supervisor")
        #endif
    }

    #if DOCKAIR_POD_RESTART_API
        func verifyFollowerStorage(_ follower: Configuration.Member) throws {
            guard let id = physical[follower.name], let storage = followerStorage[id] else {
                throw Failure("missing filesystem identities for " + follower.name)
            }
            try storage.verify(follower)
        }

        private func advanceOwnerSwap(template: String) async throws {
            guard let swap = ownerSwap else { throw Failure("missing owner replacement") }
            let name = swap.candidate.name
            let retry = swap.phase == .cleanCandidate
            if retry {
                try await detachOwnerResources(name, token: swap.token)
            }
            let followers = try swap.followers.keys.sorted().map { service in
                guard let member = members[service], states[service]?.incarnation == swap.followers[service] else {
                    throw Failure("original namespace follower changed")
                }
                try verifyFollowerStorage(member)
                return member
            }
            try swap.storage.verify(swap.candidate)
            if swap.phase == .syncPrevious {
                guard let vm = ownerVMs[name] else { throw Failure("missing retiring namespace VM") }
                try await vm.syncDisks()
                ownerSwap?.phase = .detachPrevious
            }
            if ownerSwap?.phase == .detachPrevious {
                try await detachOwnerResources(name, token: swap.expected)
                // The old VM and all its loop devices have now stopped. Keep the stale
                // container objects and private roots until Docker removes or recreates them.
                for incarnation in swap.followers.values { slots.removeValue(forKey: incarnation) }
                for disk in ([swap.previous] + followers).flatMap(\.mounts) where disk.kind == .ext4 {
                    volumeNames.removeValue(forKey: disk.source)
                }
                ownerSwap?.phase = .boot
            }
            // A failed boot may have written to a privileged service root. Preserve
            // the host-journaled inodes and only restore these private support disks.
            for (path, identity) in swap.disks {
                try require(try OwnerDiskIdentity(metadata(path)) == identity, "staged owner disk changed identity")
                if retry && path != swap.candidate.rootfs
                    && !FileManager.default.contentsEqual(atPath: path, andPath: template)
                {
                    try restoreOwnerDisk(path, identity: identity, template: template)
                }
            }
            for mount in swap.candidate.mounts where mount.directoryIdentity != nil {
                try mount.verifyDirectoryIdentity()
            }
            ownerSwap?.phase = .cleanCandidate
            try await addOwner(
                swap.candidate, token: swap.token, managed: swap.candidate.supportsOwnerManager, retry: retry,
                followers: followers, replacing: swap)
            try persistStatus()
        }

        private func restoreOwnerDisk(_ path: String, identity: OwnerDiskIdentity, template: String) throws {
            let source = Darwin.open(template, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard source >= 0 else { throw posix("open owner disk template") }
            defer { Darwin.close(source) }
            let target = Darwin.open(path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            guard target >= 0 else { throw posix("open private owner support disk") }
            defer { Darwin.close(target) }
            var info = stat()
            guard fstat(target, &info) == 0 else { throw posix("stat private owner support disk") }
            try require(try OwnerDiskIdentity(info) == identity, "staged owner support disk changed identity")
            guard fcopyfile(source, target, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
                throw posix("restore private owner support disk")
            }
            try require(
                FileManager.default.contentsEqual(atPath: template, andPath: path),
                "owner support disk restore incomplete")
        }
    #endif
}
