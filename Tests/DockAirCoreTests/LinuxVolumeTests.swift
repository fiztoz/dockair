import Darwin
import Foundation
import Testing

@testable import DockAirCore

@Test func linuxVolumesValidateOptionsBeforeCreatingResources() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    #expect(try linuxVolumeSize([:]) == nil)
    #expect(try linuxVolumeSize(["type": "ext4"]) == 1_073_741_824)
    #expect(try linuxVolumeSize(["type": "ext4", "size": "64M"]) == 67_108_864)
    #expect(try linuxVolumeSize(["type": "ext4", "size": "64g"]) == 68_719_476_736)
    for options: JSON in [
        ["type": "nfs"], ["size": "1G"], ["type": "ext4", "device": "/dev/disk0"],
        ["type": "ext4", "size": "0"], ["type": "ext4", "size": "65G"],
        ["type": "ext4", "size": "18446744073709551615G"], ["type": "ext4", "size": "1.5G"],
        ["type": "ext4", "size": "67108865"], ["type": "ext4", "size": 67_108_864],
        ["type": "none", "o": "bind", "device": "relative"], ["type": "none", "o": "bind"],
        ["type": "none", "o": "rbind", "device": "/tmp"],
    ] {
        #expect(throws: APIError.self) { _ = try store.createVolume(name: "invalid", options: options) }
        #expect(store.snapshot().volumes.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory + "/volumes/invalid"))
    }
}

@Test func localBindVolumeKeepsUserDirectoryAcrossReuseReloadAndRemoval() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let state = directory + "/state"
    let device = directory + "/workspace"
    let file = URL(fileURLWithPath: device + "/source")
    let options: JSON = ["type": "none", "o": "bind", "device": .string(device)]
    let config: JSON = ["HostConfig": ["Binds": ["source:/work", "source:/reference:ro"]]]
    let volume: JSON
    do {
        let store = try Store(directory: state)
        let (newVolume, made) = try store.createVolume(name: "source", options: options)
        #expect(made && newVolume["Options"] == options)
        volume = newVolume
        #expect(throws: APIError.self) { try store.resolveMounts(config) }
        #expect(!FileManager.default.fileExists(atPath: device))
    }
    try privateDirectory(device)
    try Data("retained".utf8).write(to: file)
    let reopened = try Store(directory: state)
    let (same, recreated) = try reopened.createVolume(name: "source")
    #expect(!recreated && same == volume)
    let (mounts, created) = try reopened.resolveMounts(config, imageVolumes: ["/work"])
    #expect(created.isEmpty && mounts.count == 2)
    #expect(mounts.map(\.rw) == [true, false])
    let resolvedDevice = URL(fileURLWithPath: device).resolvingSymlinksInPath().path
    #expect(mounts.map(\.source) == [resolvedDevice, resolvedDevice])
    #expect(mounts.allSatisfy { $0.name == "source" && $0.filesystem == nil })
    try reopened.removeVolume("source")
    #expect(try Data(contentsOf: file) == Data("retained".utf8))
    #expect(!FileManager.default.fileExists(atPath: state + "/volumes/source"))
}

@Test func linuxVolumeBackingAndReferencesSurviveStateDecoding() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let (volume, _) = try store.createVolume(name: "database", options: ["type": "ext4", "size": "64M"])
    var info = stat()
    #expect(lstat(volume["Mountpoint"].string, &info) == 0)
    #expect(info.st_mode & S_IFMT == S_IFREG)
    #expect(info.st_mode & 0o777 == 0o600)
    #expect(info.st_size >= 67_108_864)
    // Verify the formatted ext4 superblock, rather than only file existence.
    let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: volume["Mountpoint"].string))
    defer { try? handle.close() }
    try handle.seek(toOffset: 1024 + 56)
    #expect(try handle.read(upToCount: 2) == Data([0x53, 0xEF]))
    let config: JSON = ["HostConfig": ["Binds": ["database:/data"]]]
    let (mounts, created) = try store.resolveMounts(config)
    #expect(created.isEmpty)
    #expect(mounts.first?.filesystem == "ext4")
    let record = ContainerRecord(
        id: newID(), name: "database", runtimeName: "database", created: nowString(), config: config,
        platform: "", mounts: mounts)
    try store.update { $0.containers[record.id] = record }
    // Other containers may reference the disk; only one of them may run at a time.
    #expect(try store.resolveMounts(config).0.first?.filesystem == "ext4")
    #expect(throws: APIError.self) { try store.removeVolume("database") }
    let saved = try JSONDecoder().decode(
        Snapshot.self, from: Data(contentsOf: URL(fileURLWithPath: directory + "/state.json")))
    #expect(saved.containers[record.id]?.mounts.first?.filesystem == "ext4")
    #expect(saved.volumes["database"]?["Options"] == volume["Options"])
    try store.update { $0.containers.removeValue(forKey: record.id) }
    #expect(try store.resolveMounts(config).0.first?.source == volume["Mountpoint"].string)
    let duplicate: JSON = ["HostConfig": ["Binds": ["database:/one", "database:/two"]]]
    #expect(throws: APIError.self) { _ = try store.resolveMounts(duplicate) }
    try store.removeVolume("database")
    #expect(!FileManager.default.fileExists(atPath: volume["Mountpoint"].string))
}

@Test func linuxAnonymousVolumesRollbackAndLegacyMountsRemainHostBacked() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let invalid: JSON = [
        "HostConfig": [
            "Mounts": [
                ["Type": "volume", "Target": "/data"],
                ["Type": "bind", "Source": "/does-not-exist-dockair", "Target": "/other"],
            ]
        ]
    ]
    #expect(throws: APIError.self) { _ = try store.resolveMounts(invalid) }
    #expect(store.snapshot().volumes.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory + "/volumes").isEmpty)
    let (mounts, _) = try store.resolveMounts(["Volumes": ["/data": [:]]])
    #expect(mounts.first?.anonymous == true)
    #expect(mounts.first?.filesystem == "ext4")
    let legacy: JSON = [
        "Type": "volume", "Name": "legacy", "Source": "/legacy/_data", "Destination": "/data",
        "RW": true, "Anonymous": true,
    ]
    let decoded = try JSONDecoder().decode(ResolvedMount.self, from: legacy.data())
    #expect(decoded.filesystem == nil)
}

@Test func linuxVolumeRejectsReplacedBackingAndConcurrentlyRunningContainers() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let (volume, _) = try store.createVolume(name: "database", options: ["type": "ext4", "size": "64M"])
    let source = volume["Mountpoint"].string
    try FileManager.default.moveItem(atPath: source, toPath: source + ".saved")
    try FileManager.default.createSymbolicLink(atPath: source, withDestinationPath: source + ".saved")
    let config: JSON = ["Image": "alpine:3.22", "HostConfig": ["Binds": ["database:/data"]]]
    #expect(throws: APIError.self) { _ = try store.resolveMounts(config) }
    try FileManager.default.removeItem(atPath: source)
    try FileManager.default.moveItem(atPath: source + ".saved", toPath: source)
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    let firstRequest = try Request(method: "POST", uri: "/containers/create?name=first", body: config.data())
    let secondRequest = try Request(method: "POST", uri: "/containers/create?name=second", body: config.data())
    async let first = gateway.handle(firstRequest)
    async let second = gateway.handle(secondRequest)
    #expect(await [first.status, second.status] == [201, 201])
    #expect(await runtime.createCount == 2)
    // Concurrent starts hold the mutation gate, so exactly one of them runs.
    let firstStart = try Request(method: "POST", uri: "/containers/first/start")
    let secondStart = try Request(method: "POST", uri: "/containers/second/start")
    async let startFirst = gateway.handle(firstStart)
    async let startSecond = gateway.handle(secondStart)
    let started = await [startFirst, startSecond]
    #expect(started.map(\.status).sorted() == [204, 409])
    let refused = try #require(started.first { $0.status == 409 })
    #expect(
        String(decoding: refused.body, as: UTF8.self).contains("ext4 volume database is in use by running container"))
    #expect(await runtime.startCount == 1)
    let running = started[0].status == 204 ? "first" : "second"
    let waiting = running == "first" ? "second" : "first"
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/\(running)/stop?t=0")).status == 204)
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/\(waiting)/start")).status == 204)
    await gateway.closeStreams()
}
