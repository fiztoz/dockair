import Darwin
import Foundation

extension Snapshot {
    /// Retired members can still hold their mounts until the supervisor releases the VM.
    var enginePodVolumeNamesInUse: Set<String> {
        Set(
            enginePodContainers.values.flatMap { receipt in
                receipt["member"]["mounts"].array.filter { $0["type"] == "volume" }.map { $0["source"].string }
            })
    }
}

extension Store {
    func enginePodExternalDirectory(_ name: String) throws -> JSON? {
        let snapshot = snapshot()
        guard let volume = snapshot.volumes[name] else { return nil }
        try checkName(name, limit: volumeNameLimit)
        let parent = directory + "/volumes/" + name
        let path = parent + "/_data"
        guard volume["Name"] == .string(name), volume["Driver"] == "local", volume["Scope"] == "local",
            volume["Options"] == [:] || volume["Options"] == ["type": "directory"]
        else { throw unsupported("external pod mounts require a DockAir local directory volume: " + name) }
        let recordedPath = volume["Mountpoint"].string
        if recordedPath != path {
            // Foundation can spell a new data home /private/tmp, then standardize the same
            // existing home to /tmp on reopen. Only its prefix may differ. Verify that the
            // recorded home is the same owned directory before using our own fixed descendants.
            let suffix = "/volumes/" + name + "/_data"
            guard recordedPath.hasPrefix("/"), recordedPath.hasSuffix(suffix), !recordedPath.contains("\0"),
                !recordedPath.split(separator: "/").contains("..")
            else { throw conflict("external volume mountpoint disagrees with its receipt: " + name) }
            let recordedHome = String(recordedPath.dropLast(suffix.count))
            var active = stat()
            var recorded = stat()
            guard lstat(directory, &active) == 0, lstat(recordedHome, &recorded) == 0,
                active.st_mode & S_IFMT == S_IFDIR, recorded.st_mode & S_IFMT == S_IFDIR,
                active.st_uid == getuid(), recorded.st_uid == getuid(),
                active.st_dev == recorded.st_dev, active.st_ino == recorded.st_ino
            else { throw conflict("external volume mountpoint belongs to another data home: " + name) }
        }
        var info = stat()
        for component in [directory + "/volumes", parent, path] {
            guard lstat(component, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
                throw conflict("external volume directory disappeared or was replaced: " + name)
            }
        }
        let identity = enginePodDirectoryIdentity(info)
        for receipt in snapshot.enginePodContainers.values {
            for mount in receipt["member"]["mounts"].array
            where mount["type"] == "volume" && mount["source"] == .string(name) {
                guard mount["externalDirectory"] == identity else {
                    throw conflict("external volume backing changed while attached: " + name)
                }
            }
        }
        return identity
    }

    /// An empty never-mounted directory receives image contents on Docker create, even for a read-only mount.
    /// Seed a sibling first so an unreadable image or interrupted copy never exposes partial data to a client.
    func prepareEnginePodMounts(_ member: JSON, pinnedRoot: String) throws -> JSON {
        var prepared = member
        var mounts = member["mounts"].array
        var identities = [String: JSON]()
        var tree: ImageTree?
        let snapshot = snapshot()
        let used = snapshot.enginePodVolumeNamesInUse
        for mount in mounts where mount["externalDirectory"] != .null {
            let name = mount["source"].string
            var identity = identities[name] ?? mount["externalDirectory"]
            guard try enginePodExternalDirectory(name) == identity else {
                throw conflict("external volume changed during container creation: " + name)
            }
            let path = directory + "/volumes/" + name + "/_data"
            if !mount["noCopy"].bool && snapshot.pristineVolumes.contains(name)
                && !used.contains(name),
                try FileManager.default.contentsOfDirectory(atPath: path).isEmpty
            {
                if tree == nil { tree = try ImageTree(rootfs: pinnedRoot) }
                let source = mount["destination"].string
                if let tree, let entries = try tree.entries(at: source) {
                    let staging = try FileManager.default.url(
                        for: .itemReplacementDirectory, in: .userDomainMask,
                        appropriateFor: URL(fileURLWithPath: path), create: true)
                    defer { try? FileManager.default.removeItem(at: staging) }
                    let contents = staging.appendingPathComponent("_data").path
                    try FileManager.default.createDirectory(
                        atPath: contents, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    try populateHostVolume(contents, tree: tree, source: source, entries: entries)
                    let flags = O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW
                    let volumes = open(directory + "/volumes", flags)
                    guard volumes >= 0 else { throw conflict("external volume registry changed: " + name) }
                    defer { close(volumes) }
                    let parent = openat(volumes, name, flags)
                    guard parent >= 0 else { throw conflict("external volume directory changed: " + name) }
                    defer { close(parent) }
                    var destination = stat()
                    var info = stat()
                    guard lstat(contents, &info) == 0, try enginePodExternalDirectory(name) == identity,
                        fstatat(parent, "_data", &destination, AT_SYMLINK_NOFOLLOW) == 0,
                        enginePodDirectoryIdentity(destination) == identity
                    else {
                        throw conflict("external volume changed during image copy: " + name)
                    }
                    // POSIX directory rename can only replace an empty directory. Preserve data written concurrently.
                    guard renameat(AT_FDCWD, contents, parent, "_data") == 0 else {
                        throw conflict("could not publish image contents in external volume: " + name)
                    }
                    identity = enginePodDirectoryIdentity(info)
                }
            }
            guard try enginePodExternalDirectory(name) == identity else {
                throw conflict("external volume changed during container creation: " + name)
            }
            identities[name] = identity
        }
        // If a later mount populated a shared empty directory, earlier mounts use that same backing.
        for i in mounts.indices {
            if let identity = identities[mounts[i]["source"].string] { mounts[i]["externalDirectory"] = identity }
        }
        prepared["mounts"] = .array(mounts)
        return prepared
    }
}

func enginePodDirectoryIdentity(_ info: stat) -> JSON {
    [.integer(Int64(info.st_dev)), .integer(Int64(bitPattern: info.st_ino))]
}
