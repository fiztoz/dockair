import ContainerizationEXT4
import Foundation
import SystemPackage
import Testing

@testable import DockAirCore

/// File capabilities as `setcap cap_net_raw+ep` writes them (VFS_CAP_REVISION_2).
let capabilityXattr = Data([0x01, 0x00, 0x00, 0x02, 0x00, 0x20, 0x00, 0x00] + [UInt8](repeating: 0, count: 12))
/// Too large for the inode's 96 spare bytes, so the formatter stores it in an attribute block.
let blockXattr = Data((0..<200).map { UInt8($0 % 251) })

/// A root filesystem like an image's: a database directory owned by uid 999, a nested
/// tree, short and long symlinks, a hardlink pair, and extended attributes inline and in a block.
func imageRootfs(_ path: String) throws {
    FileManager.default.createFile(atPath: path, contents: nil)
    let formatter = try EXT4.Formatter(FilePath(path), minDiskSize: 64 << 20)
    let times = FileTimestamps(
        access: Date(timeIntervalSince1970: 1_700_000_000), modification: Date(timeIntervalSince1970: 1_700_000_000),
        creation: nil)
    for directory in ["/var", "/var/lib"] {
        try formatter.create(path: FilePath(directory), mode: EXT4.Inode.Mode(.S_IFDIR, 0o755))
    }
    try formatter.create(
        path: FilePath("/var/lib/db"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o700), ts: times, uid: 999, gid: 998,
        xattrs: ["user.dockair": Data("directory".utf8)])
    try formatter.create(
        path: FilePath("/var/lib/db/nested"), mode: EXT4.Inode.Mode(.S_IFDIR, 0o750), uid: 999, gid: 998)
    let payload = InputStream(data: Data((0..<300_000).map { UInt8($0 % 251) }))
    payload.open()
    defer { payload.close() }
    try formatter.create(
        path: FilePath("/var/lib/db/nested/data.bin"), mode: EXT4.Inode.Mode(.S_IFREG, 0o640), ts: times,
        buf: payload, uid: 999, gid: 998,
        xattrs: ["security.capability": capabilityXattr, "user.block": blockXattr])
    try formatter.link(link: FilePath("/var/lib/db/hardlink.bin"), target: FilePath("/var/lib/db/nested/data.bin"))
    try formatter.create(
        path: FilePath("/var/lib/db/short"), link: FilePath("nested/data.bin"),
        mode: EXT4.Inode.Mode(.S_IFLNK, 0o777))
    try formatter.create(
        path: FilePath("/var/lib/db/long"), link: FilePath(String(repeating: "a/", count: 40) + "target"),
        mode: EXT4.Inode.Mode(.S_IFLNK, 0o777))
    try formatter.close()
}

@Test func podVolumePublishesImageContentsOnceAndPreservesExistingDisk() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let source = directory + "/source.ext4"
    let volume = directory + "/data.ext4"
    try imageRootfs(source)
    try seedPodVolume(rootfs: source, destination: "/var/lib/db", output: volume, sizeMiB: 64)
    let before = try FileManager.default.attributesOfItem(atPath: volume)[.systemFileNumber] as? NSNumber
    #expect(before != nil)
    #expect(throws: POSIXError.self) {
        try seedPodVolume(rootfs: source, destination: "/absent", output: volume, sizeMiB: 64)
    }
    #expect(try FileManager.default.attributesOfItem(atPath: volume)[.systemFileNumber] as? NSNumber == before)
    let entries = try #require(try ImageTree(rootfs: volume).entries(at: "/"))
    #expect(entries.first?.uid == 999)
    #expect(entries.contains { $0.path == "nested/data.bin" })
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).sorted() == ["data.ext4", "source.ext4"])
}

@Test func enginePodExternalVolumeCopiesThePinnedImageAndRejectsSubstitutedBacking() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let image = directory + "/pin.ext4"
    try imageRootfs(image)
    let (volume, _) = try store.createVolume(name: "tools", options: ["type": "directory"])
    let path = volume["Mountpoint"].string
    let before = try #require(try store.enginePodExternalDirectory("tools"))
    let mount: JSON = [
        "source": "tools", "type": "volume", "destination": "/var/lib/db", "readOnly": true,
        "externalDirectory": before,
    ]
    var member: JSON = ["mounts": .array([mount])]
    let prepared = try store.prepareEnginePodMounts(member, pinnedRoot: image)
    #expect(prepared["mounts"].array.first?["externalDirectory"] == (try store.enginePodExternalDirectory("tools")))
    #expect(try Data(contentsOf: URL(fileURLWithPath: path + "/nested/data.bin")).count == 300_000)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: path + "/short") == "nested/data.bin")
    // Existing data remains authoritative after a failed create or a repeated copy-up attempt.
    try "preserve me".write(toFile: path + "/nested/data.bin", atomically: true, encoding: .utf8)
    _ = try store.prepareEnginePodMounts(prepared, pinnedRoot: directory + "/missing")
    #expect(try String(contentsOfFile: path + "/nested/data.bin", encoding: .utf8) == "preserve me")
    try store.update { $0.enginePodContainers["fixture"] = ["member": prepared] }
    let moved = directory + "/old-data"
    try FileManager.default.moveItem(atPath: path, toPath: moved)
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
    #expect(throws: APIError.self) { try store.enginePodExternalDirectory("tools") }
    try FileManager.default.removeItem(atPath: path)
    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: moved)
    #expect(throws: APIError.self) { try store.enginePodExternalDirectory("tools") }
    _ = try store.createVolume(name: "host-bind", options: ["type": "none", "device": .string(moved), "o": "bind"])
    #expect(throws: APIError.self) { try store.enginePodExternalDirectory("host-bind") }
    _ = try store.createVolume(name: "disk", options: ["type": "ext4", "size": "64M"])
    #expect(throws: APIError.self) { try store.enginePodExternalDirectory("disk") }
    _ = try store.createVolume(name: "empty")
    member["mounts"] = [
        [
            "source": "empty", "type": "volume", "destination": "/var/lib/db", "noCopy": true,
            "externalDirectory": try #require(try store.enginePodExternalDirectory("empty")),
        ]
    ]
    _ = try store.prepareEnginePodMounts(member, pinnedRoot: directory + "/missing")
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory + "/volumes/empty/_data").isEmpty)
}

@Test func enginePodExternalVolumeResolvesDurableMountAfterReopeningTheSameHome() throws {
    let work = "/private/tmp/dockair-volume-reopen-" + UUID().uuidString
    try privateDirectory(work)
    defer { try? FileManager.default.removeItem(atPath: work) }
    let home = work + "/state"
    let before: JSON
    let receipt: JSON
    do {
        let store = try Store(directory: home)
        (receipt, _) = try store.createVolume(name: "tools")
        before = try #require(try store.enginePodExternalDirectory("tools"))
        try "data".write(toFile: receipt["Mountpoint"].string + "/value", atomically: true, encoding: .utf8)
    }
    let reopened = try Store(directory: home)
    let currentPath = reopened.directory + "/volumes/tools/_data"
    #expect(try reopened.enginePodExternalDirectory("tools") == before)
    #expect(try String(contentsOfFile: currentPath + "/value", encoding: .utf8) == "data")
    // Exercise both macOS spellings even on Foundation versions which pick a stable one.
    let alternate =
        currentPath.hasPrefix("/private/tmp/")
        ? String(currentPath.dropFirst("/private".count)) : "/private" + currentPath
    try reopened.update { $0.volumes["tools"]?["Mountpoint"] = .string(alternate) }
    #expect(try reopened.enginePodExternalDirectory("tools") == before)
    let foreign = work + "/foreign"
    try privateDirectory(foreign)
    try reopened.update { $0.volumes["tools"]?["Mountpoint"] = .string(foreign + "/volumes/tools/_data") }
    #expect(throws: APIError.self) { try reopened.enginePodExternalDirectory("tools") }
    let alias = work + "/linked-home"
    try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: home)
    try reopened.update { $0.volumes["tools"]?["Mountpoint"] = .string(alias + "/volumes/tools/_data") }
    #expect(throws: APIError.self) { try reopened.enginePodExternalDirectory("tools") }
}

@Test func copyUpReadsAnImageSubtreeWithOwnersLinksAndHardlinks() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let rootfs = directory + "/rootfs.ext4"
    try imageRootfs(rootfs)
    let tree = try ImageTree(rootfs: rootfs)
    #expect(try tree.entries(at: "/absent") == nil)
    #expect(try tree.entries(at: "/var/lib/db/short") == nil)
    let entries = try #require(try tree.entries(at: "/var/lib/db"))
    let byPath = Dictionary(uniqueKeysWithValues: entries.map { ($0.path, $0) })
    #expect(entries.first?.path == "" && entries.first?.mode == 0o700 && entries.first?.uid == 999)
    #expect(byPath["hardlink.bin"]?.gid == 998)
    // The first name listed becomes the file; parents' entries are listed before nested ones.
    #expect(byPath["hardlink.bin"]?.kind == .file)
    #expect(byPath["nested/data.bin"]?.kind == .hardlink("hardlink.bin"))
    #expect(byPath["short"]?.kind == .symlink("nested/data.bin"))
    #expect(byPath["long"]?.kind == .symlink(String(repeating: "a/", count: 40) + "target"))
    #expect(byPath["nested/data.bin"]?.times.modification.timeIntervalSince1970 == 1_700_000_000)
    #expect(entries.first?.xattrs == ["user.dockair": Data("directory".utf8)])
    #expect(byPath["hardlink.bin"]?.xattrs == ["security.capability": capabilityXattr, "user.block": blockXattr])
    #expect(byPath["short"]?.xattrs.isEmpty == true)
    // Parents precede their children.
    #expect(entries.firstIndex { $0.path == "nested" }! < entries.firstIndex { $0.path == "nested/data.bin" }!)
}

@Test func copyUpPopulatesExt4VolumesWithOwnersAndHostVolumesWithModes() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let rootfs = directory + "/rootfs.ext4"
    try imageRootfs(rootfs)
    let tree = try ImageTree(rootfs: rootfs)
    let entries = try #require(try tree.entries(at: "/var/lib/db"))
    let payload = Data((0..<300_000).map { UInt8($0 % 251) })

    let disk = directory + "/data.ext4"
    try formatLinuxVolume(disk, size: 64 << 20)
    try populateLinuxVolume(disk, size: 64 << 20, tree: tree, source: "/var/lib/db", entries: entries)
    let volume = try EXT4.EXT4Reader(blockDevice: FilePath(disk))
    let root = try volume.stat(FilePath("/")).inode
    #expect(root.mode & 0o7777 == 0o700 && root.uid == 999 && root.gid == 998)
    #expect(!volume.exists(FilePath("/lost+found")))
    #expect(try volume.readFile(at: FilePath("/nested/data.bin")) == payload)
    let file = try volume.stat(FilePath("/nested/data.bin"))
    #expect(file.inode.uid == 999 && file.inode.mode & 0o7777 == 0o640)
    #expect(try volume.stat(FilePath("/hardlink.bin")).inodeNumber == file.inodeNumber)
    let copied = try #require(try ImageTree(rootfs: disk).entries(at: "/"))
    #expect(copied.contains { $0.path == "long" && $0.kind == .symlink(String(repeating: "a/", count: 40) + "target") })
    #expect(copied.contains { $0.path == "short" && $0.kind == .symlink("nested/data.bin") })
    #expect(!FileManager.default.fileExists(atPath: disk + ".copy-up"))
    let copiedByPath = Dictionary(uniqueKeysWithValues: copied.map { ($0.path, $0) })
    // Apple's formatter keeps the root it creates and cannot give it attributes afterwards.
    #expect(copiedByPath[""]?.xattrs == [:])
    #expect(copiedByPath["hardlink.bin"]?.xattrs == ["security.capability": capabilityXattr, "user.block": blockXattr])

    let host = directory + "/_data"
    try FileManager.default.createDirectory(atPath: host, withIntermediateDirectories: false)
    try populateHostVolume(host, tree: tree, source: "/var/lib/db", entries: entries)
    #expect(try Data(contentsOf: URL(fileURLWithPath: host + "/nested/data.bin")) == payload)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: host + "/short") == "nested/data.bin")
    var info = stat()
    var linked = stat()
    #expect(stat(host + "/nested/data.bin", &info) == 0 && lstat(host + "/hardlink.bin", &linked) == 0)
    #expect(info.st_ino == linked.st_ino && info.st_mode & 0o777 == 0o640)
    #expect(stat(host, &info) == 0 && info.st_mode & 0o777 == 0o700)
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func copyUpDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    try imageRootfs(directory + "/rootfs.ext4")
    let runtime = FixtureRuntime()
    await runtime.setRootFilesystem(directory + "/rootfs.ext4")
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    func create(_ arguments: [String]) async throws -> ContainerRecord {
        let result = try await docker.run(["create"] + arguments + ["alpine:3.22", "true"])
        try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(!String(decoding: result.stderr, as: UTF8.self).contains("not copied"))
        return try store.container(
            String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
    do {
        // An anonymous ext4 volume receives the files and the directory's owner.
        let anonymous = try #require(try await create(["-v", "/var/lib/db"]).mounts.first)
        #expect(anonymous.filesystem == "ext4")
        let disk = try EXT4.EXT4Reader(blockDevice: FilePath(anonymous.source))
        #expect(try disk.stat(FilePath("/")).inode.uid == 999)
        #expect(try disk.readFile(at: FilePath("/nested/data.bin")).count == 300_000)
        #expect(store.snapshot().volumes[anonymous.name]?["Options"] == ["type": "ext4", "size": "64G"])

        // A named host-directory volume receives the files once, at its first mount.
        let named = try #require(try await create(["-v", "cache:/var/lib/db/nested"]).mounts.first)
        #expect(named.filesystem == nil)
        let file = named.source + "/data.bin"
        #expect(try Data(contentsOf: URL(fileURLWithPath: file)).count == 300_000)
        #expect(store.snapshot().pristineVolumes.isEmpty)
        try FileManager.default.removeItem(atPath: file)
        _ = try await create(["-v", "cache:/var/lib/db/nested"])
        #expect(!FileManager.default.fileExists(atPath: file))

        // A destination the image lacks leaves a new volume empty.
        let empty = try #require(try await create(["-v", "fresh:/srv/none"]).mounts.first)
        #expect(try FileManager.default.contentsOfDirectory(atPath: empty.source).isEmpty)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test func extendedAttributeParserRejectsMalformedBuffers() throws {
    var result: [String: Data] = [:]
    #expect(throws: APIError.self) { try parseExtendedAttributes([0, 0, 0, 0], entries: 4, values: 4, into: &result) }
    // Header, then one entry (name "a", index 1 = "user.") whose value runs past the buffer.
    var buffer: [UInt8] = [0x00, 0x00, 0x02, 0xEA]
    buffer += [1, 1, 0x40, 0x00, 0, 0, 0, 0, 0x10, 0, 0, 0, 0, 0, 0, 0] + Array("a".utf8) + [0, 0, 0]
    #expect(throws: APIError.self) { try parseExtendedAttributes(buffer, entries: 4, values: 4, into: &result) }
    // The same entry with its value in bounds parses, and four zero bytes end the list.
    buffer[6] = 24
    buffer[12] = 3
    buffer += [0, 0, 0, 0] + Array("yes".utf8)
    try parseExtendedAttributes(buffer, entries: 4, values: 4, into: &result)
    #expect(result == ["user.a": Data("yes".utf8)])
}
