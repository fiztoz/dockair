import Darwin
import Foundation

/// apple/container#2051: macOS 27.3 fixes vmnet bridge reuse independently of the Container version.
/// An older host without an anchor still needs the managed and mixed-network start guards.
package enum NetworkBridgePolicy: Sendable {
    case anchored, unanchored, native

    package static func cli(
        override: String?, version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> Self {
        if override == "1" { return .anchored }
        if (version.majorVersion, version.minorVersion) >= (27, 3) { return .native }
        return override == "0" ? .unanchored : .anchored
    }
}

let defaultAnchorName = "dockair-anchor-default"
/// Docker's ID for the built-in network, which has no stored record.
private let defaultAnchorID = "dockair-default"
// Answers nothing beyond the guest's own loopback; the helper only has to stay attached.
private let defaultAnchorCorefile = ". {\n  bind 127.0.0.1\n  errors\n}\n"

/// The config directory identifies the native helper's creator across independent stores.
/// An fd follows its directory inode and the kernel releases its lock on process exit.
final class DefaultAnchorLease: Sendable {
    private let fd: Int32
    private let directory: String
    private let device: dev_t
    private let inode: ino_t

    init?(_ directory: String, exclusive: Bool) throws {
        let fd = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid() else {
            close(fd)
            throw conflict("cannot establish ownership of the default anchor configuration directory")
        }
        guard flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        self.fd = fd
        self.directory = directory
        device = info.st_dev
        inode = info.st_ino
    }

    func protects(_ path: String) -> Bool {
        var info = stat()
        return path == directory && lstat(path, &info) == 0 && info.st_dev == device && info.st_ino == inode
    }

    deinit {
        flock(fd, LOCK_UN)
        close(fd)
    }
}

private func defaultAnchorDirectory(_ anchor: JSON) -> String? {
    guard ownsDefaultAnchor(anchor) else { return nil }
    let mounts = anchor["configuration"]["mounts"].array.filter { $0["destination"].string == "/config" }
    guard mounts.count == 1, let source = mounts.first?["source"].optionalString, source.hasPrefix("/") else {
        return nil
    }
    return URL(fileURLWithPath: source).resolvingSymlinksInPath().path
}

extension Gateway {
    /// Apple Container 1.7.1 removes a network's host bridge with its last guest, and a
    /// network returning from empty can take over a bridge another network now uses
    /// (docs/NETWORK_BRIDGE_COLLISION.md). Managed networks keep their service DNS helper
    /// attached; this idle helper does the same for the built-in network.
    func refreshDefaultAnchor(_ native: [String: JSON]) async {
        guard anchorDefaultNetwork else {
            guard !anchorRetired else { return }
            do {
                try await retireDefaultAnchor(native[defaultAnchorName])
                anchorError = nil
                anchorRetired = true
            } catch {
                anchorError = "disabled (\(error))"
            }
            return
        }
        if let retry = anchorRetryAfter, retry > Date() { return }
        do {
            try await ensureDefaultAnchor(native[defaultAnchorName])
            anchorRetryAfter = nil
            anchorError = nil
        } catch {
            let message = String(describing: error)
            if anchorError != message {
                FileHandle.standardError.write(Data("DockAir: default network anchor: \(message)\n".utf8))
            }
            anchorError = message
            anchorRetryAfter = Date().addingTimeInterval(5)
        }
    }

    private var localAnchorDirectory: String {
        URL(fileURLWithPath: store.directory).resolvingSymlinksInPath().appendingPathComponent("anchor").path
    }

    func ownsLocalDefaultAnchor(_ native: JSON) -> Bool {
        defaultAnchorDirectory(native) == localAnchorDirectory
    }

    private func retireDefaultAnchor(_ observed: JSON?) async throws {
        guard let observed, ownsLocalDefaultAnchor(observed) else { return }
        guard let lease = try DefaultAnchorLease(localAnchorDirectory, exclusive: true) else {
            throw conflict("another gateway is using the default network anchor")
        }
        defer { withExtendedLifetime(lease) {} }
        let containers = try await runtime.containers()
        guard let anchor = containers.first(where: { $0["id"].string == defaultAnchorName }),
            ownsLocalDefaultAnchor(anchor)
        else { return }
        guard lease.protects(localAnchorDirectory) else {
            throw conflict("default network anchor configuration changed while acquiring its lease")
        }
        let others = containers.filter { $0["id"].string != defaultAnchorName }
        if bridgePolicy != .native, containerState(anchor) == "running",
            !canReattachNetwork("default", containers: others)
        {
            throw conflict("retaining the last default attachment while other networks have running guests")
        }
        do { try await runtime.delete(defaultAnchorName, force: true) } catch {
            if runtimeError(error).status != 404 { throw error }
        }
    }

    /// Acquire the built-in bridge before a new managed DNS helper can claim its previous bridge.
    func prepareMixedDefaultBridge() async throws {
        guard bridgePolicy != .native else { return }
        if anchorDefaultNetwork {
            let anchor = try await runtime.containers().first { $0["id"].string == defaultAnchorName }
            try await ensureDefaultAnchor(anchor)
        } else {
            let attached = try await runtime.containers().contains { guest in
                containerState(guest) == "running"
                    && guest["status"]["networks"].array.contains { $0["network"].string == "default" }
            }
            guard attached else {
                throw conflict(
                    "mixed bridge networking needs a running built-in bridge attachment; enable the default bridge anchor or start a bridge workload first"
                )
            }
        }
    }

    private func ensureDefaultAnchor(_ observed: JSON?) async throws {
        var anchor = observed
        if let observed, let source = defaultAnchorDirectory(observed), source != localAnchorDirectory,
            defaultAnchorStoreIsGone(source)
        {
            try await removeOrphanedDefaultAnchor(source)
            anchor = nil
        }
        let directory: String
        if let anchor {
            guard let source = defaultAnchorDirectory(anchor) else {
                anchorLease = nil
                throw conflict("default network anchor name belongs to another resource: \(defaultAnchorName)")
            }
            directory = source
            if containerState(anchor) == "running" {
                if anchorLease?.protects(directory) == true { return }
            } else if directory != localAnchorDirectory {
                anchorLease = nil
                throw conflict("stopped default network anchor belongs to a different DockAir store")
            }
        } else {
            directory = localAnchorDirectory
        }
        if directory == localAnchorDirectory, containerState(anchor) != "running" {
            try privateDirectory(store.directory + "/anchor")
        }
        let lease: DefaultAnchorLease
        if let held = anchorLease, held.protects(directory) {
            lease = held
        } else {
            anchorLease = nil
            guard let acquired = try DefaultAnchorLease(directory, exclusive: false) else {
                throw conflict("the default network anchor is being retired")
            }
            lease = acquired
        }
        // The creator can retire its helper between our inventory read and lock acquisition.
        let containers = try await runtime.containers()
        let existing = containers.first { $0["id"].string == defaultAnchorName }
        if let existing {
            guard let mounted = defaultAnchorDirectory(existing), lease.protects(mounted) else {
                throw conflict("default network anchor ownership changed while acquiring its lease")
            }
            if containerState(existing) == "running" {
                anchorLease = lease
                return
            }
        }
        guard lease.protects(localAnchorDirectory) else {
            throw conflict("stopped default network anchor belongs to a different DockAir store")
        }
        try checkDefaultBridgeAvailability(containers)
        let corefile = directory + "/Corefile"
        let contents = Data(defaultAnchorCorefile.utf8)
        if (try? Data(contentsOf: URL(fileURLWithPath: corefile))) != contents {
            try contents.write(to: URL(fileURLWithPath: corefile), options: .atomic)
        }
        if existing == nil { try await runtime.create(defaultAnchorRecord(directory: directory), network: "default") }
        _ = try await runtime.start(defaultAnchorName)
        anchorLease = lease
    }

    /// A helper whose creating store was deleted, typically a verifier's temporary directory,
    /// has no owner left to start or retire it, and no gateway can lease its missing
    /// configuration directory. Replace it rather than run without a built-in bridge anchor.
    private func removeOrphanedDefaultAnchor(_ directory: String) async throws {
        let containers = try await runtime.containers()
        guard let current = containers.first(where: { $0["id"].string == defaultAnchorName }) else { return }
        guard defaultAnchorDirectory(current) == directory else {
            throw conflict("default network anchor ownership changed while replacing an orphaned helper")
        }
        let running = containerState(current) == "running"
        if running {
            let others = containers.filter { $0["id"].string != defaultAnchorName }
            guard canReattachNetwork("default", containers: others) else {
                throw conflict(
                    "keeping an orphaned default network anchor from a removed store while other networks have running guests"
                )
            }
        }
        // Without force, a stopped helper that something started meanwhile is left alone.
        do { try await runtime.delete(defaultAnchorName, force: running) } catch {
            if runtimeError(error).status != 404 { throw error }
        }
        FileHandle.standardError.write(
            Data("DockAir: default network anchor: replaced a helper left by a removed store (\(directory))\n".utf8))
    }
}

/// The configuration directory sits directly in its creator's store. Only a store that no longer
/// exists marks the helper as orphaned; a live owner that lost its directory recreates it.
private func defaultAnchorStoreIsGone(_ directory: String) -> Bool {
    var info = stat()
    let store = URL(fileURLWithPath: directory).deletingLastPathComponent().path
    return lstat(store, &info) != 0 && errno == ENOENT
}

/// A returning default network can reclaim an occupied bridge. Check the live inventory
/// before attaching either the anchor or a workload, including while reconciliation is deferred.
func checkDefaultBridgeAvailability(_ containers: [JSON]) throws {
    guard canReattachNetwork("default", containers: containers) else {
        throw conflict("deferred while other networks have running containers and the built-in network has none")
    }
}

func canReattachNetwork(_ name: String, containers: [JSON]) -> Bool {
    let attached = Set(
        containers.filter { containerState($0) == "running" }.flatMap {
            $0["status"]["networks"].array.map { $0["network"].string }
        })
    return attached.isEmpty || attached.contains(name)
}

func ownsDefaultAnchor(_ native: JSON) -> Bool {
    let labels = native["configuration"]["labels"]
    return labels["io.dockair.id"].string == defaultAnchorID && labels["io.dockair.anchor"].string == "default"
}

func defaultAnchorRecord(directory: String) -> ContainerRecord {
    ContainerRecord(
        id: defaultAnchorID, name: defaultAnchorName, runtimeName: defaultAnchorName, created: nowString(),
        config: [
            "Image": .string(serviceDNSImage), "Entrypoint": ["/coredns"], "Cmd": ["-conf", "/config/Corefile"],
            "User": "0", "Labels": ["io.dockair.anchor": "default"],
            // 200 MiB is the smallest guest Apple Container 1.7 accepts.
            "HostConfig": ["Memory": 209_715_200, "NanoCpus": 1_000_000_000, "ReadonlyRootfs": true],
        ], platform: "linux/arm64",
        mounts: [
            ResolvedMount(
                type: "bind", name: "", source: directory, destination: "/config", rw: false, anonymous: false)
        ])
}
