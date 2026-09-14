import Darwin
import Foundation
import SystemPackage

extension Store {
    func createVolume(name: String, labels: JSON = [:], options: JSON = [:], driver: String = "local") throws -> (
        JSON, Bool
    ) {
        let name = name.isEmpty ? String(newID().prefix(32)) : name
        try checkName(name)
        guard driver.isEmpty || driver == "local", options.isEmpty else {
            throw unsupported("custom volume drivers or options")
        }
        let snapshot = snapshot()
        if let volume = snapshot.volumes[name] { return (volume, false) }
        if snapshot.volumes.keys.contains(where: { $0.lowercased() == name.lowercased() }) {
            throw conflict("volume name differs only by case")
        }
        let directory = directory + "/volumes/" + name
        let mountpoint = directory + "/_data"
        var info = stat()
        guard lstat(directory, &info) != 0, errno == ENOENT else {
            throw conflict("untracked volume directory exists: \(name)")
        }
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try FileManager.default.createDirectory(
                atPath: mountpoint, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
            let volume: JSON = [
                "Name": .string(name), "Driver": "local", "Mountpoint": .string(mountpoint),
                "CreatedAt": .string(nowString()), "Scope": "local", "Labels": labels.isEmpty ? [:] : labels,
                "Options": [:],
            ]
            try update { $0.volumes[name] = volume }
            return (volume, true)
        } catch {
            try? FileManager.default.removeItem(atPath: directory)
            throw error
        }
    }

    func removeVolume(_ name: String, ignoringContainer: String? = nil) throws {
        let snapshot = snapshot()
        guard snapshot.volumes[name] != nil else { throw missing("volume", name) }
        for record in snapshot.containers.values
        where record.id != ignoringContainer && record.mounts.contains(where: { $0.name == name }) {
            throw conflict("volume \(name) is in use by container \(record.name)")
        }
        try checkName(name)
        let directory = directory + "/volumes/" + name
        let trash = self.directory + "/volumes/.removed-" + newID()
        let renamed = rename(directory, trash) == 0
        if !renamed && errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do { try update { $0.volumes.removeValue(forKey: name) } } catch {
            if renamed { rename(trash, directory) }
            throw error
        }
        if renamed { try FileManager.default.removeItem(atPath: trash) }
    }

    func resolveMounts(_ config: JSON) throws -> ([ResolvedMount], [String]) {
        var requests = config["HostConfig"]["Mounts"].array
        for bind in config["HostConfig"]["Binds"].strings {
            let parts = bind.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard (2...3).contains(parts.count) else { throw invalid("mount must be SOURCE:/absolute/target[:ro|rw]") }
            if parts.count == 3 && !["ro", "rw"].contains(parts[2]) { throw unsupported("mount option \(parts[2])") }
            requests.append([
                "Type": .string(parts[0].hasPrefix("/") ? "bind" : "volume"), "Source": .string(parts[0]),
                "Target": .string(parts[1]), "ReadOnly": .bool(parts.count == 3 && parts[2] == "ro"),
            ])
        }
        // Guest destinations must not follow the host's filesystem symlinks.
        let explicit = Set(requests.map { FilePath($0["Target"].string).lexicallyNormalized().string })
        for target in config["Volumes"].object.keys.sorted()
        where !explicit.contains(FilePath(target).lexicallyNormalized().string) {
            requests.append(["Type": "volume", "Target": .string(target)])
        }
        var resolved: [ResolvedMount] = []
        var created: [String] = []
        var targets: Set<String> = []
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
                for key in ["BindOptions", "VolumeOptions", "TmpfsOptions"] where !mount[key].isEmpty {
                    throw unsupported("mount option \(key)")
                }
                var source = mount["Source"].string
                var name = ""
                let type = mount["Type"].string
                let anonymous = type == "volume" && source.isEmpty
                switch type {
                case "bind":
                    guard source.hasPrefix("/"), FileManager.default.fileExists(atPath: source) else {
                        throw invalid("bind source must be an existing absolute host path")
                    }
                    source = URL(fileURLWithPath: source).resolvingSymlinksInPath().path
                case "volume":
                    let (volume, isNew) = try createVolume(name: source)
                    name = volume["Name"].string
                    source = volume["Mountpoint"].string
                    if isNew { created.append(name) }
                    var info = stat()
                    guard lstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                        throw conflict("volume directory missing or replaced: \(name)")
                    }
                default: throw unsupported("mount type \(type)")
                }
                if source.contains(where: { ":,\0".contains($0) }) {
                    throw invalid("mount paths cannot contain colons, commas or NUL bytes")
                }
                resolved.append(
                    ResolvedMount(
                        type: type, name: name, source: source, destination: target, rw: !mount["ReadOnly"].bool,
                        anonymous: anonymous))
            }
            return (resolved, created)
        } catch {
            for name in created { try? removeVolume(name) }
            throw error
        }
    }
}
