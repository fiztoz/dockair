import Containerization
import Foundation

func validIncarnation(_ value: String) -> Bool {
    value.utf8.count == 24 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

final class ReplacementDevices: VZInstanceExtension, HotplugProvider, @unchecked Sendable {
    private let podID: String
    private let lock = NSLock()
    private weak var instance: VZVirtualMachineInstance?
    private var roots: [String: (path: String, slot: Int)] = [:]
    // Boot-time exports keyed by host directory. The guest source is the VZ
    // share tag; each new OCI mount can choose its own destination and narrow access.
    private var shares: [String: AttachedFilesystem] = [:]
    private var replacementDirectories: [String: [String: ReplacementDirectory]] = [:]
    private var installedDirectories: Set<String> = []

    init(podID: String) { self.podID = podID }

    func didCreate(_ vm: VZVirtualMachineInstance) throws {
        lock.withLock { instance = vm }
        vm.hotplugProvider = self
        // Linux rw bind mounts inherit device policy from their original mount.
        // Set nodev at the ext4 volume itself before vminitd mounts it.
        vm.withMountRegistry { registry in
            if var volumes = registry[podID] {
                for i in volumes.indices { volumes[i].options.append("nodev") }
                registry[podID] = volumes
            }
        }
    }

    private func machine() throws -> VZVirtualMachineInstance {
        guard let vm = lock.withLock({ instance }) else { throw Failure("missing replacement VM") }
        return vm
    }

    func rememberShares(of id: String, member: Configuration.Member) throws {
        guard let mounts = try machine().mounts[id] else { throw Failure("member mount registry missing") }
        for attachment in member.mounts where attachment.kind == .directory {
            let source = try canonical(attachment.source)
            guard
                let mount = mounts.dropFirst().first(where: {
                    $0.type == "virtiofs" && $0.destination == attachment.destination
                })
            else { throw Failure("boot directory share is missing from the member mount registry") }
            lock.withLock {
                if shares[source] == nil || !attachment.readOnly { shares[source] = mount }
            }
        }
    }

    func attach(id: String, path: String, slot: Int, mounts: [Configuration.Attachment] = []) {
        lock.withLock {
            roots[id] = (path, slot)
            let additional = mounts.filter { $0.directoryIdentity != nil }
            if !additional.isEmpty {
                replacementDirectories[id] = Dictionary(
                    uniqueKeysWithValues: additional.enumerated().map { index, mount in
                        (mount.destination, ReplacementDirectory(mount: mount, tag: "da-" + id + "-" + String(index)))
                    })
            }
        }
    }

    func forget(_ id: String) {
        lock.withLock {
            roots.removeValue(forKey: id)
            replacementDirectories.removeValue(forKey: id)
        }
    }

    func hotplug(_ root: Mount, id: String) async throws -> AttachedFilesystem {
        guard let entry = lock.withLock({ roots[id] }), entry.path == root.source,
            root.type == "ext4", root.destination == "/", root.options == ["nodev"]
        else { throw Failure("unrecognized replacement root") }
        return .init(type: "ext4", source: "/dev/loop" + String(entry.slot), destination: "/", options: ["nodev"])
    }

    func hotplugVirtioFS(_ mounts: [Mount], id: String) async throws {
        let grants = try lock.withLock {
            try require(roots[id] != nil, "unknown live member")
            for mount in mounts { _ = try directoryShare(for: mount, id: id) }
            return Array(replacementDirectories[id]?.values ?? [:].values)
        }
        if !grants.isEmpty {
            try ReplacementDirectory.update(on: machine(), grants: grants, adding: true)
            _ = lock.withLock { installedDirectories.insert(id) }
        }
    }

    private func directoryShare(for mount: Mount, id: String) throws -> AttachedFilesystem {
        if let grant = replacementDirectories[id]?[mount.destination] { return try grant.filesystem(for: mount) }
        guard var share = shares[mount.source],
            Set(mount.options) == Set(share.options) || Set(mount.options) == Set(share.options + ["ro"])
        else { throw Failure("directory share source or access mode was not enrolled in this VM") }
        share.destination = mount.destination
        share.options = mount.options
        return share
    }

    func registerMounts(id: String, rootfs: AttachedFilesystem, additionalMounts: [Mount]) throws {
        let vm = try machine()
        let extra = try lock.withLock {
            try require(roots[id] != nil, "unrecognized live member")
            return try additionalMounts.map { mount -> AttachedFilesystem in
                switch mount.runtimeOptions {
                case .any:
                    return .init(
                        type: mount.type, source: mount.source, destination: mount.destination, options: mount.options)
                case .virtiofs:
                    return try directoryShare(for: mount, id: id)
                default: throw Failure("unexpected replacement device")
                }
            }
        }
        vm.withMountRegistry { $0[id] = [rootfs] + extra }
    }

    func releaseHotplug(id: String) async throws {
        // The original VZ shares remain mounted for this VM's lifetime. Only
        // remove per-candidate registry entries; ioctl detach is acknowledged separately.
        if lock.withLock({ roots[id] != nil }) {
            _ = try machine().withMountRegistry { $0.removeValue(forKey: id) }
        }
    }

    func releaseVirtioFS(id: String) async throws {
        let grants: [ReplacementDirectory] = lock.withLock {
            guard installedDirectories.contains(id), let directories = replacementDirectories[id] else { return [] }
            return Array(directories.values)
        }
        if !grants.isEmpty {
            try ReplacementDirectory.update(on: machine(), grants: grants, adding: false)
            _ = lock.withLock { installedDirectories.remove(id) }
        }
    }

    private func withAgent(_ action: (any VirtualMachineAgent) async throws -> Void) async throws {
        let agent = try await machine().dialAgent()
        do {
            try await action(agent)
            try await agent.close()
        } catch {
            try? await agent.close()
            throw error
        }
    }

    func preparePrivateShares() async throws {
        // LinuxPod mounted only directory shares. No member has started or
        // bound a path from the VZ unified VirtioFS mount yet.
        try require(try machine().virtiofsLayout == .unified, "live replacement requires VZ unified shares")
        try await withAgent { agent in
            try await agent.umount(path: "/run/virtiofs", flags: 0)
            try await agent.mount(
                .init(type: "virtiofs", source: "virtiofs", destination: "/run/virtiofs", options: ["nodev"]))
        }
    }

    func createDeviceDirectory(_ id: String) async throws {
        let path = "/run/dockair-dev-" + id
        try await withAgent { agent in
            try await agent.mkdir(path: path, all: true, perms: 0o755)
            try await agent.mount(
                .init(type: "tmpfs", source: "tmpfs", destination: path, options: ["nosuid", "mode=0755"]))
            // vmexec replaces this entry with the symlink to the private devpts.
            try await agent.mkdir(path: path + "/ptmx", all: false, perms: 0o700)
        }
    }

    func releaseDeviceDirectory(_ id: String) async throws {
        try await withAgent { agent in try await agent.umount(path: "/run/dockair-dev-" + id, flags: 0) }
    }

    static func isolate(_ config: inout LinuxPod.ContainerConfiguration, id: String) {
        config.mounts.removeAll { $0.destination == "/dev" }
        config.mounts.append(
            .any(type: "none", source: "/run/dockair-dev-" + id, destination: "/dev", options: ["bind"]))
        for name in ["null", "zero", "full", "random", "urandom", "tty"] {
            let path = "/dev/" + name
            config.mounts.append(.any(type: "none", source: path, destination: path, options: ["bind"]))
        }
        config.process.capabilities.bounding.removeAll { $0 == .mknod }
        config.process.capabilities.permitted.removeAll { $0 == .mknod }
        config.process.capabilities.effective.removeAll { $0 == .mknod }
    }
}
