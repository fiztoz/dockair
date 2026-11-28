import Containerization
import ContainerizationEXT4
import Darwin
import Foundation

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func require(_ value: Bool, _ message: String) throws {
    guard value else { throw Failure(message) }
}

func posix(_ operation: String) -> Failure {
    Failure("\(operation): \(String(cString: strerror(errno)))")
}

func canonical(_ path: String) throws -> String {
    try require(path.hasPrefix("/") && !path.utf8.contains(0), "expected an absolute path")
    guard let result = realpath(path, nil) else { throw posix("realpath \(path)") }
    defer { free(result) }
    return String(cString: result)
}

func metadata(_ path: String) throws -> stat {
    var value = stat()
    guard lstat(path, &value) == 0 else { throw posix("lstat \(path)") }
    return value
}

func privateDirectory(_ path: String) throws -> String {
    let info = try metadata(path)
    try require(
        info.st_mode & S_IFMT == S_IFDIR && info.st_mode & 0o777 == 0o700 && info.st_uid == geteuid(),
        "work directory must be user-owned, mode 0700 and not a symlink")
    return try canonical(path)
}

func ownedFile(_ path: String) throws -> String {
    let info = try metadata(path)
    try require(
        info.st_mode & S_IFMT == S_IFREG && info.st_uid == geteuid() && info.st_nlink == 1,
        "expected a user-owned regular file with one hard link: \(path)")
    return try canonical(path)
}

private func contains(_ parent: String, _ path: String) -> Bool {
    parent == path || path.hasPrefix(parent == "/" ? "/" : parent + "/")
}

private func guestPath(_ path: String) -> Bool {
    path.hasPrefix("/") && !path.utf8.contains(0)
        && !path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." })
}

func commandIsValid(_ command: [String]) -> Bool {
    !command.isEmpty && !command[0].isEmpty && command.allSatisfy { !$0.utf8.contains(0) }
}

struct Configuration: Decodable, Sendable {
    struct NetworkAttachment: Decodable, Sendable, Equatable {
        let name: String
        let aliases: [String]
    }

    struct Port: Codable, Sendable, Equatable {
        let target: Int
        let published: Int
        let hostIP: String
        let `protocol`: String
    }

    struct Attachment: Decodable, Sendable, Equatable {
        enum Kind: String, Decodable { case directory, ext4 }
        let kind: Kind
        let source: String
        let destination: String
        let readOnly: Bool
        let directoryIdentity: [UInt64]?

        func verifyDirectoryIdentity() throws {
            let info = try metadata(source)
            try require(
                try canonical(source) == source && info.st_mode & S_IFMT == S_IFDIR
                    && directoryIdentity == [UInt64(UInt32(bitPattern: info.st_dev)), info.st_ino],
                "replacement bind source changed identity")
        }
    }

    struct Member: Decodable, Sendable, Equatable {
        let name: String
        let rootfs: String
        let command: [String]
        let environment: [String]
        let workingDir: String
        let uid: UInt32
        let gid: UInt32
        let user: String?
        let mounts: [Attachment]
        let restart: String?
        let namespaceOwner: String?
        let networkAttachments: [NetworkAttachment]?
        let ports: [Port]?
        let initProcess: Bool?
        let stopSignal: String?
        let sysPtrace: Bool?
        let seccompUnconfined: Bool?
    }

    let id: String
    let kernel: String
    let initfs: String
    let cpus: Int
    let memoryMiB: UInt64
    let members: [Member]
    let liveReplacement: Bool?
    let managerRoot: String?
    let projectManagerRoots: [String: String]?
    let managerBinary: String?
    let replacementDir: String?
    let projectNetworks: [String]?
    let deferMemberStart: Bool?
    let projectInitfs: [String: String]?
    let projectDNSRoots: [String: String]?
    let projectDNSDirectory: String?

    func owner(of member: Member) -> String {
        projectNetworks == nil ? id : (member.namespaceOwner ?? member.name)
    }

    var owners: [String] {
        projectNetworks == nil ? [id] : members.filter { owner(of: $0) == $0.name }.map(\.name)
    }

    static func validID(_ id: String) -> Bool {
        id.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$"#, options: .regularExpression) != nil
    }

    func validateAddedFollower(_ member: Member, addedOwner: Member? = nil) throws {
        let owner = owner(of: member)
        try require(
            deferMemberStart == true && (projectManagerRoots?[owner] != nil || addedOwner?.name == owner)
                && owner != member.name
                && Self.validID(member.name) && member.name != id
                && (member.networkAttachments ?? []).isEmpty && (member.ports ?? []).isEmpty,
            "expected a follower sharing an enrolled namespace")
        try Self.validateProcess(member)
        let bootMounts = addedOwner?.mounts ?? members.filter { self.owner(of: $0) == owner }.flatMap(\.mounts)
        var targets = Set<String>()
        for mount in member.mounts {
            try require(mount.directoryIdentity == nil, "new follower cannot request a replacement bind")
            try validateMountTarget(mount.destination, owner: owner, targets: &targets, managed: true)
            let source = try canonical(mount.source)
            try require(
                try bootMounts.contains {
                    try $0.kind == mount.kind && (mount.readOnly || !$0.readOnly) && canonical($0.source) == source
                }, "follower mount requires a source and access mode already enrolled in the owner VM")
        }
    }

    func validateFollowerReplacement(_ updated: Member, previous: Member, active: [Member], work: String) throws {
        let original = Dictionary(uniqueKeysWithValues: previous.mounts.map { ($0.destination, $0) })
        var targets = Set<String>()
        let disks = active.flatMap(\.mounts).filter { $0.kind == .ext4 }.map(\.source)
        struct GenerationOwner: Decodable { let state: String }
        let grant = try JSONDecoder().decode(
            GenerationOwner.self,
            from: Data(contentsOf: URL(fileURLWithPath: try ownedFile(work + "/owner.json"))))
        let state = URL(fileURLWithPath: try privateDirectory(grant.state))
        try require(
            state.lastPathComponent == id && state.deletingLastPathComponent().lastPathComponent == "pods",
            "invalid Engine state location for a follower replacement")
        let home = state.deletingLastPathComponent().deletingLastPathComponent().path
        let protected = [work, home, try canonical(kernel)] + disks
        for mount in updated.mounts {
            try validateMountTarget(mount.destination, owner: owner(of: updated), targets: &targets, managed: true)
            if let prior = original[mount.destination] {
                try require(prior == mount, "a replacement cannot alter an existing mount")
            } else {
                try require(
                    mount.readOnly
                        || !previous.mounts.contains {
                            $0.kind == .directory && $0.readOnly
                                && (contains(mount.source, $0.source) || contains($0.source, mount.source))
                        }, "new writable bind overlaps a retained read-only share")
                try require(
                    mount.kind == .directory && mount.directoryIdentity != nil
                        && !previous.mounts.contains { contains(mount.destination, $0.destination) },
                    "only additional host directory binds may be attached to a replacement")
            }
            if mount.directoryIdentity != nil {
                try mount.verifyDirectoryIdentity()
                try require(
                    !protected.contains { contains($0, mount.source) || contains(mount.source, $0) },
                    "replacement bind would expose private runtime storage")
            }
        }
        try require(
            updated.mounts.filter { original[$0.destination] != nil } == previous.mounts,
            "replacement dropped or reordered existing mounts")
    }

    func validateOwnerMounts(_ member: Member, active: [Member], work: String, managed: Bool) throws {
        var targets = Set<String>()
        let disks = active.flatMap(\.mounts).filter { $0.kind == .ext4 }.map(\.source)
        let otherVMDisks = Set(
            active.filter { owner(of: $0) != member.name }
                .flatMap(\.mounts).filter { $0.kind == .ext4 }.map(\.source))
        let shares = active.flatMap(\.mounts).filter { $0.kind == .directory }.map(\.source)
        let newDisks = member.mounts.filter { $0.kind == .ext4 }.map(\.source)
        let newShares = member.mounts.filter { $0.kind == .directory }.map(\.source)
        for mount in member.mounts {
            try validateMountTarget(mount.destination, owner: member.name, targets: &targets, managed: managed)
            let path = try canonical(mount.source)
            try require(path == mount.source, "expected an exact owner mount source")
            if mount.kind == .ext4 {
                _ = try ownedFile(path)
                try require(
                    !contains(work, path) && path != (try canonical(kernel)) && !otherVMDisks.contains(path),
                    "an owner needs an exclusive data volume distinct from its VM files")
                try require(
                    !shares.contains { contains($0, path) }, "an existing directory share exposes the new volume")
            } else {
                try require(try metadata(path).st_mode & S_IFMT == S_IFDIR, "owner bind source must be a directory")
            }
        }
        let protected = disks + newDisks + [try canonical(kernel)]
        for share in newShares {
            try require(
                !contains(share, work) && !contains(work, share) && !protected.contains { contains(share, $0) },
                "owner bind would expose private VM storage")
        }
    }

    private func validateMountTarget(
        _ destination: String, owner: String, targets: inout Set<String>, managed: Bool = false
    ) throws {
        try require(
            guestPath(destination) && destination != "/" && !destination.hasSuffix("/")
                && !destination.contains("//") && targets.insert(destination).inserted,
            "invalid or duplicate guest mount: \(destination)")
        if managed || (liveReplacement == true && (projectNetworks == nil || projectManagerRoots?[owner] != nil)) {
            try require(
                !["/dev", "/proc", "/sys"].contains { contains($0, destination) },
                "live replacement reserves the workload device and kernel mounts")
        }
        if projectNetworks != nil {
            try require(!contains(destination, "/etc/resolv.conf"), "a project mount would hide service DNS")
        }
    }

    static func validateProcess(_ member: Member) throws {
        try require(commandIsValid(member.command), "invalid member command")
        try require(
            guestPath(member.workingDir)
                && member.environment.allSatisfy {
                    !$0.utf8.contains(0) && $0.first != "=" && $0.contains("=")
                }, "invalid member working directory or environment")
        try require(member.user?.utf8.contains(0) != true, "invalid member user")
        try require(["no", "unless-stopped"].contains(member.restart ?? "no"), "unsupported restart policy")
        if let stopSignal = member.stopSignal { _ = try Signal(stopSignal) }
    }

    func validate(in work: String) throws {
        try require(
            Self.validID(id) && Set(members.map(\.name)).count == members.count, "invalid pod or duplicate members")
        let bootDisks: [String]
        if let projectNetworks {
            bootDisks = try validateProject(networks: projectNetworks, work: work)
        } else {
            try require(members.count == 2, "expected a pod with two distinct members")
            try require(
                projectInitfs == nil && projectDNSRoots == nil && projectDNSDirectory == nil && deferMemberStart != true
                    && members.allSatisfy {
                        $0.namespaceOwner == nil && $0.networkAttachments == nil
                            && $0.ports == nil && $0.initProcess != true
                    }, "project network options require project networking")
            bootDisks = [initfs]
        }
        try require(
            cpus > 0 && cpus <= Int.max / 100_000 && memoryMiB > 0
                && memoryMiB <= UInt64(Int64.max) / (1024 * 1024), "invalid VM resources")
        let kernelPath = try canonical(kernel)
        try require(try metadata(kernelPath).st_mode & S_IFMT == S_IFREG, "invalid kernel")
        var protected = Set([kernelPath])
        for disk in bootDisks + members.map(\.rootfs) {
            let path = try ownedFile(disk)
            try require(
                (path as NSString).deletingLastPathComponent == work && protected.insert(path).inserted,
                "root and init disks must be distinct private clones inside the work directory")
        }
        for disk in projectDNSRoots?.values ?? [:].values {
            try require(
                FileManager.default.contentsEqual(atPath: disk, andPath: initfs),
                "DNS root must be a private clone of the trusted init image")
        }
        if liveReplacement == true {
            #if DOCKAIR_POD_RESTART_API
                guard let managerBinary, let replacementDir else {
                    throw Failure("missing manager inputs")
                }
                let roots: [String]
                if projectNetworks != nil {
                    guard deferMemberStart == true, managerRoot == nil, let projectManagerRoots,
                        Set(projectManagerRoots.keys).isSubset(of: Set(owners))
                    else { throw Failure("management roots must belong to existing Engine namespace owners") }
                    roots = Array(projectManagerRoots.values)
                } else {
                    guard let managerRoot, projectManagerRoots == nil else { throw Failure("invalid manager roots") }
                    roots = [managerRoot]
                }
                for disk in roots {
                    let root = try ownedFile(disk)
                    try require(
                        (root as NSString).deletingLastPathComponent == work && protected.insert(root).inserted,
                        "manager requires its own private disk")
                    try require(
                        FileManager.default.contentsEqual(atPath: root, andPath: initfs),
                        "management root must be a fresh clone of the trusted init image")
                }
                let directory = try privateDirectory((managerBinary as NSString).deletingLastPathComponent)
                try require(
                    directory == work + "/manager-bin" && managerBinary == directory + "/loop-manager"
                        && (try ownedFile(managerBinary)) == managerBinary
                        && FileManager.default.isExecutableFile(atPath: managerBinary)
                        && (try FileManager.default.contentsOfDirectory(atPath: directory)) == ["loop-manager"],
                    "manager must use the private verified helper directory")
                try require(
                    try privateDirectory(replacementDir) == work + "/replacements", "invalid image staging directory")
            #else
                throw Failure("live replacement requires the opt-in supervisor build")
            #endif
        } else {
            try require(
                managerRoot == nil && projectManagerRoots == nil && managerBinary == nil && replacementDir == nil,
                "unexpected manager inputs")
        }
        var directories: [String] = []
        var volumes = Set<String>()
        var volumeOwners: [String: String] = [:]
        for member in members {
            try require(
                Self.validID(member.name) && member.name != id && commandIsValid(member.command),
                "invalid member ID or command")
            try require(
                projectNetworks != nil && deferMemberStart == true
                    || (member.sysPtrace != true && member.seccompUnconfined != true),
                "debugger process options require an Engine-managed member")
            try Self.validateProcess(member)
            #if !DOCKAIR_POD_RESTART_API
                try require(member.restart != "unless-stopped", "unless-stopped needs the opt-in pod restart SDK")
            #endif
            var targets = Set<String>()
            for mount in member.mounts {
                try validateMountTarget(mount.destination, owner: owner(of: member), targets: &targets)
                let source = try canonical(mount.source)
                switch mount.kind {
                case .directory:
                    try require(
                        try metadata(mount.source).st_mode & S_IFMT == S_IFDIR,
                        "directory share needs an exact directory")
                    directories.append(source)
                case .ext4:
                    _ = try ownedFile(mount.source)
                    try require(!protected.contains(source), "volume must be distinct from VM boot disks")
                    if let previous = volumeOwners[source] {
                        try require(previous == owner(of: member), "an ext4 volume cannot be attached to multiple VMs")
                    }
                    volumeOwners[source] = owner(of: member)
                    volumes.insert(source)
                }
            }
        }
        protected.formUnion(volumes)
        for directory in directories {
            try require(
                !contains(directory, work) && !contains(work, directory)
                    && !protected.contains(where: { contains(directory, $0) }),
                "directory share would expose supervisor state or a VM disk")
        }
    }
}

func createVolume(path: String, sizeMiB: UInt64) throws {
    try require(
        path.hasPrefix("/") && !path.utf8.contains(0) && sizeMiB >= 1 && sizeMiB <= UInt64(UInt32.max) / 256,
        "expected new absolute ext4 path and a valid size in MiB")
    _ = try privateDirectory((path as NSString).deletingLastPathComponent)
    let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw posix("create new volume") }
    defer { Darwin.close(fd) }
    do {
        let image = try EXT4.Formatter(.init(path), minDiskSize: sizeMiB * 1024 * 1024)
        try image.unlink(path: "/lost+found")
        try image.close()
    } catch {
        var first = stat()
        if fstat(fd, &first) == 0, let current = try? metadata(path),
            current.st_ino == first.st_ino && current.st_dev == first.st_dev
        {
            _ = unlink(path)
        }
        throw error
    }
}
