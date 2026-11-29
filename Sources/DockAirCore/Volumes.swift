import ContainerizationEXT4
import Darwin
import Foundation
import SystemPackage

enum BindConsistency: String {
    case `default`, consistent, cached, delegated

    func validate(type: String) throws {
        guard type == "bind" else { throw unsupported("mount consistency \(rawValue) for \(type)") }
        switch self {
        case .cached, .delegated: return
        case .consistent, .default:
            throw unsupported("immediate host/guest consistency (\(rawValue)) on stock Apple VirtioFS bind mounts")
        }
    }
}

extension Store {
    func createVolume(name: String, labels: JSON = [:], options: JSON = [:], driver: String = "local") throws -> (
        JSON, Bool
    ) {
        // Like Moby, every generated name marks the volume anonymous for prune.
        var labels = labels
        if name.isEmpty { labels[anonymousVolumeLabel] = "" }
        let name = name.isEmpty ? String(newID().prefix(32)) : name
        let snapshot = snapshot()
        if snapshot.enginePodVolumes.keys.contains(where: { $0.lowercased() == name.lowercased() }) {
            throw conflict("a stock container cannot claim a project-owned volume: " + name)
        }
        try checkName(name, limit: volumeNameLimit)
        guard driver.isEmpty || driver == "local" else { throw unsupported("custom volume drivers") }
        let size = try linuxVolumeSize(options)
        if let volume = snapshot.volumes[name] { return (volume, false) }
        if snapshot.volumes.keys.contains(where: { $0.lowercased() == name.lowercased() }) {
            throw conflict("volume name differs only by case")
        }
        let directory = directory + "/volumes/" + name
        // For a local bind volume only the metadata directory belongs to DockAir.
        let device = options["device"].optionalString
        let mountpoint = device ?? directory + (size == nil ? "/_data" : "/data.ext4")
        var info = stat()
        guard lstat(directory, &info) != 0, errno == ENOENT else {
            throw conflict("untracked volume directory exists: \(name)")
        }
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            if let size {
                try formatLinuxVolume(mountpoint, size: size)
            } else if device == nil {
                try FileManager.default.createDirectory(
                    atPath: mountpoint, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
            }
            let volume: JSON = [
                "Name": .string(name), "Driver": "local", "Mountpoint": .string(mountpoint),
                "CreatedAt": .string(nowString()), "Scope": "local", "Labels": labels.isEmpty ? [:] : labels,
                "Options": options.isEmpty ? [:] : options,
            ]
            try update {
                $0.volumes[name] = volume
                $0.pristineVolumes.insert(name)
                if options.isEmpty { $0.undecidedVolumes.insert(name) }
            }
            return (volume, true)
        } catch {
            try? FileManager.default.removeItem(atPath: directory)
            throw error
        }
    }

    func removeVolume(_ name: String, ignoringContainer: String? = nil) throws {
        let snapshot = snapshot()
        guard snapshot.volumes[name] != nil else { throw missing("volume", name) }
        guard !snapshot.enginePodVolumeNamesInUse.contains(name) else { throw conflict("volume is in use: " + name) }
        for record in snapshot.containers.values
        where record.id != ignoringContainer && record.mounts.contains(where: { $0.name == name }) {
            throw conflict("volume \(name) is in use by container \(record.name)")
        }
        try checkName(name, limit: volumeNameLimit)
        let directory = directory + "/volumes/" + name
        let trash = self.directory + "/volumes/.removed-" + newID()
        let renamed = rename(directory, trash) == 0
        if !renamed && errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            try update {
                $0.volumes.removeValue(forKey: name)
                $0.undecidedVolumes.remove(name)
                $0.pristineVolumes.remove(name)
            }
        } catch {
            if renamed { rename(trash, directory) }
            throw error
        }
        if renamed { try FileManager.default.removeItem(atPath: trash) }
    }

    func resolveMounts(
        _ config: JSON, imageVolumes: [String] = [], imageWorkingDirectory: String = "", engineSocket: String? = nil,
        hostDockerSocket: String = "/var/run/docker.sock", inheritedAnonymous: [String: String] = [:]
    ) throws -> ([ResolvedMount], [String]) {
        let declared = imageVolumes.map { FilePath($0).lexicallyNormalized().string }
        let workingDirectory = FilePath(imageWorkingDirectory).lexicallyNormalized().string
        var requests = config["HostConfig"]["Mounts"].array
        var shortBindModes: [String: String] = [:]
        for bind in config["HostConfig"]["Binds"].strings {
            let parts = bind.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard (2...3).contains(parts.count) else { throw invalid("mount must be SOURCE:/absolute/target[:mode]") }
            let bind = parts[0].hasPrefix("/")
            let mode = parts.count == 3 ? parts[2] : ""
            let options =
                mode.isEmpty ? [] : mode.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            let consistency = options.compactMap(BindConsistency.init(rawValue:))
            // Moby's Linux -v parser accepts one access mode, one SELinux label and one
            // consistency mode. Only the structured Mount API accepts the literal "default".
            guard options.allSatisfy({ ["ro", "rw", "z", "Z"].contains($0) || BindConsistency(rawValue: $0) != nil }),
                options.filter({ $0 == "ro" || $0 == "rw" }).count <= 1,
                options.filter({ $0 == "z" || $0 == "Z" }).count <= 1,
                consistency.isEmpty || (bind && consistency.count == 1 && consistency.first != .default)
            else { throw unsupported("mount option \(mode)") }
            if let consistency = consistency.first {
                try consistency.validate(type: "bind")
                shortBindModes[parts[1]] = mode
            }
            var request: JSON = [
                "Type": .string(bind ? "bind" : "volume"), "Source": .string(parts[0]),
                "Target": .string(parts[1]), "ReadOnly": .bool(options.contains("ro")),
            ]
            // Moby creates a missing `-v` source (`ParseMountRaw` skips the existence check).
            if bind { request["BindOptions"] = ["CreateMountpoint": true] }
            requests.append(request)
        }
        // Guest destinations must not follow the host's filesystem symlinks.
        let explicit = Set(
            (requests.map { $0["Target"].string } + tmpfsTargets(config)).map {
                FilePath($0).lexicallyNormalized().string
            })
        for target in config["Volumes"].object.keys.sorted()
        where !explicit.contains(FilePath(target).lexicallyNormalized().string) {
            requests.append(["Type": "volume", "Target": .string(target)])
        }
        var resolved: [ResolvedMount] = []
        var created: [String] = []
        var missingSources: [Int] = []
        // Moby refuses a bind or mount over a `--tmpfs` destination ("duplicate mount point").
        var targets = Set(config["HostConfig"]["Tmpfs"].object.keys.map { FilePath($0).lexicallyNormalized().string })
        do {
            for mount in requests {
                let requestedTarget = mount["Target"].string
                let target = FilePath(requestedTarget).lexicallyNormalized().string
                guard requestedTarget.hasPrefix("/"), target != "/",
                    !requestedTarget.contains(where: { ":,\0".contains($0) })
                else {
                    throw invalid("mount target must be an absolute non-root path")
                }
                guard targets.insert(target).inserted else { throw invalid("duplicate mount destination \(target)") }
                let type = mount["Type"].string
                // A tmpfs has no host source; the runtime mounts it from `tmpfsMounts`.
                if type == "tmpfs" {
                    _ = try tmpfsMountOptions(mount)
                    continue
                }
                for key in ["BindOptions", "VolumeOptions", "TmpfsOptions"] where !mount[key].isEmpty {
                    if key == "BindOptions", type == "bind",
                        mount[key].object.allSatisfy({ entry in
                            guard case .bool = entry.value else { return false }
                            return entry.key == "CreateMountpoint"
                        })
                    {
                        continue
                    }
                    throw unsupported("mount option \(key)")
                }
                var source = mount["Source"].string
                var name = ""
                var filesystem: String?
                let anonymous = type == "volume" && source.isEmpty
                switch type {
                case "bind":
                    guard source.hasPrefix("/") else { throw invalid("bind source must be an absolute host path") }
                    // Docker Desktop serves its engine there. Without one on this Mac, the bind
                    // reaches this gateway's socket through Apple's Unix-socket forwarding.
                    if let engineSocket, FilePath(source).lexicallyNormalized().string == hostDockerSocket,
                        !FileManager.default.fileExists(atPath: source)
                    {
                        source = engineSocket
                    }
                    if FileManager.default.fileExists(atPath: source) {
                        source = URL(fileURLWithPath: source).resolvingSymlinksInPath().path
                    } else {
                        guard mount["BindOptions"]["CreateMountpoint"].bool else {
                            throw invalid(
                                "invalid mount config for type \"bind\": bind source path does not exist: \(source)")
                        }
                        // Created only once every mount is valid.
                        missingSources.append(resolved.count)
                    }
                case "volume":
                    // A Compose recreation keeps the disk for a target-only volume. The
                    // gateway verified the old container and its anonymous mounts under its mutation gate.
                    if anonymous, let previous = inheritedAnonymous[target] {
                        guard snapshot().volumes[previous] != nil else {
                            throw conflict("anonymous volume \(previous) disappeared during recreation")
                        }
                        source = previous
                    }
                    var (volume, isNew) = try createVolume(
                        name: source, options: anonymous ? ["type": "ext4", "size": "64G"] : [:])
                    name = volume["Name"].string
                    if isNew { created.append(name) }
                    if snapshot().undecidedVolumes.contains(name) {
                        // Image-declared paths hold data whose owner the image sets, such as a
                        // database directory; Apple's shared directories cannot keep owners. An
                        // image's WORKDIR mounted as a volume is its data directory too: Redis and
                        // Valkey declare none but `chown` their working directory.
                        let data =
                            declared.contains { target == $0 || target.hasPrefix($0 + "/") }
                            || linuxEngineStoragePaths.contains(target)
                            || (workingDirectory.hasPrefix("/") && workingDirectory != "/"
                                && target == workingDirectory)
                        volume = try settleVolumeBacking(
                            name, ext4: data && !resolved.contains(where: { $0.name == name }))
                    }
                    source = volume["Mountpoint"].string
                    if volume["Options"]["type"] == "none" {
                        source = URL(fileURLWithPath: source).resolvingSymlinksInPath().path
                    }
                    filesystem = volume["Options"]["type"].string == "ext4" ? "ext4" : nil
                    var info = stat()
                    guard lstat(source, &info) == 0,
                        info.st_mode & S_IFMT == (filesystem == nil ? S_IFDIR : S_IFREG)
                    else {
                        throw conflict("volume backing missing or replaced: \(name)")
                    }
                    // Other containers may reference the disk; `startContainer` lets one run at a time.
                    if filesystem != nil {
                        guard info.st_uid == getuid(), info.st_nlink == 1,
                            !resolved.contains(where: { $0.name == name })
                        else {
                            throw conflict("ext4 volume can be mounted only once per container: \(name)")
                        }
                    }
                default: throw unsupported("mount type \(type)")
                }
                if source.contains(where: { ":,\0".contains($0) }) {
                    throw invalid("mount paths cannot contain colons, commas or NUL bytes")
                }
                resolved.append(
                    ResolvedMount(
                        type: type, name: name, source: source, destination: target, rw: !mount["ReadOnly"].bool,
                        anonymous: anonymous, filesystem: filesystem, bindMode: shortBindModes[requestedTarget]))
            }
            // Moby's `MountPoint.Setup` creates the source with mode 0755.
            for index in missingSources {
                let source = resolved[index].source
                do {
                    try FileManager.default.createDirectory(
                        atPath: source, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
                } catch {
                    throw APIError(500, "error while creating mount source path '\(source)': \(error)")
                }
                resolved[index].source = URL(fileURLWithPath: source).resolvingSymlinksInPath().path
            }
            // Database data on a bind mount, such as `./postgres:/var/lib/postgresql/data`: VirtioFS
            // cannot keep Linux owners, so a new or empty source folder at, under or above an image
            // VOLUME path holds a sparse ext4 disk that is mounted instead (the user's decision).
            for index in resolved.indices where resolved[index].type == "bind" {
                let target = FilePath(resolved[index].destination).lexicallyNormalized().string
                guard
                    declared.contains(where: {
                        target == $0 || target.hasPrefix($0 + "/") || $0.hasPrefix(target + "/")
                    }), let (disk, new) = try bindVolumeDisk(resolved[index].source)
                else { continue }
                guard !resolved.contains(where: { $0.name == disk }) else {
                    throw conflict("ext4 volume can be mounted only once per container: \(disk)")
                }
                resolved[index].source = disk
                resolved[index].name = disk
                resolved[index].filesystem = "ext4"
                // A new disk takes the image directory's owner and mode at copy-up, as the folder
                // would be writable by any user on a plain share; Mattermost writes its config there.
                if new { try update { $0.pristineVolumes.insert(disk) } }
            }
            return (resolved, created)
        } catch {
            for name in created { try? removeVolume(name) }
            throw error
        }
    }
}

let bindVolumeDiskName = ".dockair-volume.ext4"

/// Paths where an image keeps data whose owner it sets: its `VOLUME`s, and PostgreSQL's
/// `PGDATA` for images such as `supabase/postgres` that declare no `VOLUME`.
func imageDataPaths(_ imageConfig: JSON) -> [String] {
    let pgdata = imageConfig["Env"].strings.first { $0.hasPrefix("PGDATA=") }.map { String($0.dropFirst(7)) }
    return Array(imageConfig["Volumes"].object.keys) + (pgdata.map { $0.hasPrefix("/") ? [$0] : [] } ?? [])
}

/// The disk backing a database bind mount: formatted when the folder is empty (Finder's
/// `.DS_Store` aside), reused when it holds only that disk, and nil when it holds anything else,
/// so existing files are never hidden behind a disk. `new` is true when the disk was just formatted.
func bindVolumeDisk(_ folder: String) throws -> (disk: String, new: Bool)? {
    var info = stat()
    guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
    let disk = folder + "/" + bindVolumeDiskName
    let entries = try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0 != ".DS_Store" }
    if entries.isEmpty {
        try formatLinuxVolume(disk, size: automaticVolumeSize)
        return (disk, true)
    }
    guard entries == [bindVolumeDiskName] else { return nil }
    guard lstat(disk, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1
    else { throw conflict("bind volume disk is not a regular file owned by this user: \(disk)") }
    return (disk, false)
}

/// An inner container engine keeps owned files and overlay layers here, which an Apple shared
/// directory cannot hold: Docker in Docker fails at `chmod /var/lib/docker`. Docker's own
/// `docker:dind` image declares this path as a VOLUME; the Dev Containers docker-in-docker
/// Feature mounts a named volume there instead, so treat it as image-declared.
let linuxEngineStoragePaths: Set<String> = ["/var/lib/docker"]

extension Store {
    /// Chooses the backing of an undecided volume at its first mount. A volume still empty and
    /// unreferenced becomes a sparse ext4 disk; otherwise it keeps its host directory.
    func settleVolumeBacking(_ name: String, ext4: Bool) throws -> JSON {
        let snapshot = snapshot()
        guard var volume = snapshot.volumes[name], snapshot.undecidedVolumes.contains(name) else {
            throw missing("volume", name)
        }
        let directory = volume["Mountpoint"].string
        let unreferenced =
            !snapshot.enginePodVolumeNamesInUse.contains(name)
            && !snapshot.containers.values.contains { $0.mounts.contains { $0.name == name } }
        let empty = (try? FileManager.default.contentsOfDirectory(atPath: directory).isEmpty) ?? false
        if ext4 && unreferenced && empty && directory == self.directory + "/volumes/" + name + "/_data" {
            let disk = self.directory + "/volumes/" + name + "/data.ext4"
            do {
                try formatLinuxVolume(disk, size: automaticVolumeSize)
                guard rmdir(directory) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            } catch {
                unlink(disk)
                throw error
            }
            volume["Mountpoint"] = .string(disk)
            // Inspect reports the backing, as for `--opt type=ext4`; Compose compares only its config-hash label.
            volume["Options"] = ["type": "ext4", "size": "64G"]
        }
        let settled = volume
        try update {
            $0.volumes[name] = settled
            $0.undecidedVolumes.remove(name)
        }
        return settled
    }
}

/// Docker volumes grow with the host disk; a sparse disk uses space only as data is written.
let automaticVolumeSize: UInt64 = 64 << 30

func formatLinuxVolume(_ path: String, size: UInt64) throws {
    let fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    close(fd)
    let formatter = try EXT4.Formatter(
        FilePath(path), minDiskSize: size, journal: .init(size: 4 * 1024 * 1024, defaultMode: .ordered))
    // Database initializers require an empty data directory.
    try formatter.unlink(path: FilePath("/lost+found"))
    try formatter.close()
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.synchronize()
}

/// Bounds formatter work and disk capacity before creating any resources.
func linuxVolumeSize(_ options: JSON) throws -> UInt64? {
    guard !options.isEmpty else { return nil }
    if options["type"] == "none" {
        guard Set(options.object.keys) == ["type", "device", "o"],
            let mode = options["o"].optionalString, ["bind", "bind,rw", "rw,bind"].contains(mode)
        else { throw unsupported("local directory volumes require type=none, o=bind and device=/absolute/path") }
        guard let path = options["device"].optionalString, path.hasPrefix("/"),
            !path.contains(where: { ":,\0".contains($0) })
        else { throw invalid("a local bind volume needs an absolute host directory") }
        return nil
    }
    // `type=directory` keeps a shared host directory and opts out of automatic ext4.
    if options.object.count == 1 && options["type"] == "directory" { return nil }
    guard case .object = options, options.object.keys.allSatisfy({ ["type", "size"].contains($0) }),
        options["type"] == "ext4"
    else {
        throw unsupported(
            "local volume options (use type=ext4 with optional size, type=directory, or type=none with o=bind and device)"
        )
    }
    guard options["size"] != .null else { return 1024 * 1024 * 1024 }
    guard case .string(let value) = options["size"], !value.isEmpty else {
        throw invalid("volume size must be a string")
    }
    var digits = value.lowercased()
    var multiplier: UInt64 = 1
    if let suffix = digits.last, let shift = ["k": 10, "m": 20, "g": 30][String(suffix)] {
        multiplier <<= shift
        digits.removeLast()
    }
    guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }), let number = UInt64(digits) else {
        throw invalid("volume size must be bytes or an integer with K, M or G suffix")
    }
    let (bytes, overflow) = number.multipliedReportingOverflow(by: multiplier)
    // Typed bounds: Swift 6.3's type checker times out on the untyped literal range.
    let smallest: UInt64 = 64 << 20
    let largest: UInt64 = 64 << 30
    guard !overflow, (smallest...largest).contains(bytes), bytes % 4096 == 0 else {
        throw invalid("ext4 volume size must be 64 MiB–64 GiB and aligned to 4096 bytes")
    }
    return bytes
}
