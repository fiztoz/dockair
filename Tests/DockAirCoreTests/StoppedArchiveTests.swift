import ContainerResource
import ContainerRuntimeClient
import Containerization
import Darwin
import Foundation
import Testing

@testable import DockAirCore

actor FixtureArchiveSession: RuntimeArchiveSession {
    nonisolated let containerName = "fixture-filesystem-helper"
    nonisolated let root = "/dockair-target"
    var closes = 0
    var commits = 0
    var closeFailed = false
    var commitFailed = false
    private var holdClose = false
    private var continuation: CheckedContinuation<Void, Never>?
    var closePending: Bool { continuation != nil }
    func pauseClose() { holdClose = true }
    func failClose() { closeFailed = true }
    func failCommit() { commitFailed = true }
    func releaseClose() {
        holdClose = false
        continuation?.resume()
        continuation = nil
    }
    func close() async throws {
        closes += 1
        if holdClose { await withCheckedContinuation { continuation = $0 } }
        if closeFailed { throw APIError(502, "fixture cleanup failure") }
    }
    func commit() throws {
        if commitFailed { throw conflict("fixture container changed") }
        commits += 1
    }
}

private func stoppedFixture(_ directory: String) async throws -> (Gateway, FixtureRuntime, FixtureArchiveSession) {
    let (gateway, runtime) = try await archiveFixture(directory)
    var native = try await runtime.container("archive")
    native["status"]["state"] = "stopped"
    await runtime.replaceSnapshot("archive", with: native)
    let session = FixtureArchiveSession()
    await runtime.useStoppedArchive(session)
    return (gateway, runtime, session)
}

@Test func stoppedArchiveClonesPreserveOriginalUntilPublishAndDetectChanges() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let original = directory + "/original"
    let cloned = directory + "/clone"
    try Data("original".utf8).write(to: URL(fileURLWithPath: original))
    do {
        let disk = try ArchiveDiskClone(original: original, cloned: cloned)
        let writer = try FileHandle(forWritingTo: URL(fileURLWithPath: cloned))
        try writer.write(contentsOf: Data("replaced".utf8))
        try writer.close()
        #expect(try String(contentsOfFile: original, encoding: .utf8) == "original")
        try disk.publish()
        #expect(try String(contentsOfFile: original, encoding: .utf8) == "replaced")
        #expect(!FileManager.default.fileExists(atPath: cloned))
    }
    do {
        let disk = try ArchiveDiskClone(original: original, cloned: cloned)
        try Data("external-write".utf8).write(to: URL(fileURLWithPath: original))
        #expect(throws: APIError.self) { try disk.publish() }
        #expect(try String(contentsOfFile: original, encoding: .utf8) == "external-write")
    }
}

@Test func stoppedArchiveDiskRejectsLinksAndReplacedInodes() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let original = directory + "/original"
    let cloned = directory + "/clone"
    try Data("original".utf8).write(to: URL(fileURLWithPath: original))
    try FileManager.default.createSymbolicLink(atPath: directory + "/link", withDestinationPath: original)
    #expect(throws: (any Error).self) { _ = try ArchiveDiskClone(original: directory + "/link", cloned: cloned) }
    #expect(link(original, directory + "/hardlink") == 0)
    #expect(throws: APIError.self) { _ = try ArchiveDiskClone(original: original, cloned: cloned) }
    #expect(unlink(directory + "/hardlink") == 0)
    let disk = try ArchiveDiskClone(original: original, cloned: cloned)
    try Data("replacement".utf8).write(to: URL(fileURLWithPath: original), options: .atomic)
    #expect(throws: APIError.self) { try disk.publish() }
    #expect(try String(contentsOfFile: original, encoding: .utf8) == "replacement")
}

@Test func stoppedArchivesRefuseMountsAndGeneratedPaths() throws {
    let record = ContainerRecord(
        id: "test", name: "test", runtimeName: "test", created: nowString(),
        config: ["HostConfig": ["Tmpfs": ["/scratch": ""]]], platform: "",
        mounts: [
            .init(type: "bind", name: "", source: "/private/tmp", destination: "/app/data", rw: true, anonymous: false)
        ])
    for path in ["/app/data", "/app/./data/file", "/scratch/file", "/etc/resolv.conf", "/dev/null", "/sys/kernel"] {
        #expect(throws: APIError.self) { try validateStoppedArchivePath(path, record: record, recursive: false) }
    }
    try validateStoppedArchivePath("/", record: record, recursive: false)
    try validateStoppedArchivePath("/app/other", record: record, recursive: true)
    #expect(throws: APIError.self) { try validateStoppedArchivePath("/app", record: record, recursive: true) }
    #expect(throws: APIError.self) { try validateStoppedArchivePath("/", record: record, recursive: true) }
}

@Test func stoppedArchiveRoutesCloseHelpersBeforeCommittingAndKeepUserPaths() async throws {
    for method in ["HEAD", "GET", "PUT"] {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let (gateway, runtime, session) = try await stoppedFixture(directory)
        let result = await gateway.handle(
            try Request(
                method: method, uri: "/containers/archive/archive?path=/tmp",
                body: tarEntry(name: "file", content: "payload")))
        #expect(result.status == 200)
        #expect(await session.closes == 1)
        #expect(await session.commits == (method == "PUT" ? 1 : 0))
        let commands = await runtime.archiveRequests
        #expect(commands.allSatisfy { $0["Cmd"].strings.contains("/dockair-target/tmp") })
        let header = try #require(result.headers["X-Docker-Container-Path-Stat"] ?? (method == "PUT" ? "" : nil))
        if method != "PUT" {
            #expect(try JSON.decode(#require(Data(base64Encoded: header)))["name"].string == "tmp")
        }
        #expect(await runtime.startCount == 0)
        await gateway.closeStreams()
    }
}

@Test func stoppedArchiveFailuresNeverPublishAndAlwaysClose() async throws {
    for mode in ["invalid-tar", "blocked-entry", "import-failure", "close-failure", "changed-target"] {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let (gateway, runtime, session) = try await stoppedFixture(directory)
        if mode == "import-failure" { await runtime.archiveResult("import", code: 1) }
        if mode == "close-failure" { await session.failClose() }
        if mode == "changed-target" { await session.failCommit() }
        let entry = mode == "invalid-tar" ? "../escape" : mode == "blocked-entry" ? "etc/resolv.conf" : "tmp/file"
        let response = await gateway.handle(
            try Request(
                method: "PUT", uri: "/containers/archive/archive?path=/",
                body: tarEntry(name: entry, content: "payload")))
        #expect(response.status >= 400, "\(mode)")
        #expect(await session.closes == 1)
        #expect(await session.commits == 0)
        #expect(await runtime.startCount == 0)
        await gateway.closeStreams()
    }
}

@Test func stoppedArchiveCancellationWaitsForCleanupAndDoesNotCommit() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, runtime, session) = try await stoppedFixture(directory)
    await session.pauseClose()
    let task = Task {
        await gateway.handle(
            try Request(
                method: "PUT", uri: "/containers/archive/archive?path=/tmp",
                body: tarEntry(name: "file", content: "payload")))
    }
    // Alone the upload reaches cleanup in milliseconds; in the full parallel
    // suite it has taken 2.7-3.5 s, so wait for the state rather than ~1 s.
    try await eventually(timeout: .seconds(30)) { await session.closePending }
    #expect(await session.closePending)
    task.cancel()
    let deletion = Task { await gateway.handle(try Request(method: "DELETE", uri: "/containers/archive")) }
    try await Task.sleep(for: .milliseconds(20))
    #expect(try await runtime.container("archive")["id"].string == "archive")
    await session.releaseClose()
    #expect(try await task.value.status >= 400)
    #expect(try await deletion.value.status == 204)
    #expect(await session.commits == 0)
    #expect(await session.closes == 1)
    await gateway.closeStreams()
}

private func initialArchiveFixture(_ directory: String) throws -> (URL, ArchiveDiskClone) {
    let bundlePath = URL(fileURLWithPath: directory).appendingPathComponent("target", isDirectory: true)
    for name in ["image.ext4", "initfs.ext4", "kernel.bin"] {
        try Data(name.utf8).write(to: URL(fileURLWithPath: directory + "/" + name))
    }
    try RuntimeConfiguration(
        path: bundlePath,
        initialFilesystem: .block(
            format: "ext4", source: directory + "/initfs.ext4", destination: "/", options: ["ro"]),
        kernel: .init(path: URL(fileURLWithPath: directory + "/kernel.bin"), platform: .linuxArm),
        containerRootFilesystem: .block(
            format: "ext4", source: directory + "/image.ext4", destination: "/", options: []),
        options: .init(autoRemove: false)
    )
    .writeRuntimeConfiguration()
    return (bundlePath, try ArchiveDiskClone(original: directory + "/image.ext4", cloned: directory + "/clone.ext4"))
}

@Test func stoppedArchiveInitialBundlePublishesTogetherWithoutChangingImage() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (path, disk) = try initialArchiveFixture(directory)
    let initial = try ArchiveInitialBundle(path: path)
    try Data("uploaded-rootfs".utf8).write(to: URL(fileURLWithPath: disk.cloned))
    let staged = try initial.stage(disk: disk, directory: directory)
    #expect(try FileManager.default.contentsOfDirectory(atPath: path.path) == ["runtime-configuration.json"])
    try initial.publish(staged)
    let bundle = ContainerResource.Bundle(path: path)
    #expect(try bundle.containerRootfs.source == bundle.containerRootfsBlock.path)
    #expect(try bundle.kernel.path.path == path.appendingPathComponent("kernel.bin").path)
    #expect(try String(contentsOf: bundle.containerRootfsBlock, encoding: .utf8) == "uploaded-rootfs")
    #expect(try String(contentsOfFile: disk.original, encoding: .utf8) == "image.ext4")
    #expect(try FileManager.default.contentsOfDirectory(atPath: staged.path) == ["runtime-configuration.json"])
    #expect(try RuntimeConfiguration.readRuntimeConfiguration(from: path).path == path)
}

@Test func stoppedArchiveInitialBundleRejectsChangedConfigurationAndDirectory() throws {
    for mode in ["config", "new-file", "directory", "symlink"] {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let (path, disk) = try initialArchiveFixture(directory)
        let initial = try ArchiveInitialBundle(path: path)
        let staged = try initial.stage(disk: disk, directory: directory)
        let config = path.appendingPathComponent("runtime-configuration.json")
        switch mode {
        case "config": try Data("changed".utf8).write(to: config)
        case "new-file": try Data().write(to: path.appendingPathComponent("config.json"))
        case "directory":
            try FileManager.default.moveItem(at: path, to: path.appendingPathExtension("old"))
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        default:
            try FileManager.default.removeItem(at: config)
            try FileManager.default.createSymbolicLink(atPath: config.path, withDestinationPath: disk.original)
        }
        #expect(throws: APIError.self) { try initial.publish(staged) }
        #expect(FileManager.default.fileExists(atPath: staged.appendingPathComponent("rootfs.ext4").path))
        #expect(try String(contentsOfFile: disk.original, encoding: .utf8) == "image.ext4")
    }
}

@Test func stoppedArchiveReadonlyRootRejectsUploadBeforeCreatingHelper() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, runtime, _) = try await stoppedFixture(directory)
    let store = await gateway.store
    let record = try store.container("archive")
    try store.update { $0.containers[record.id]?.config["HostConfig"]["ReadonlyRootfs"] = true }
    let response = await gateway.handle(
        try Request(
            method: "PUT", uri: "/containers/archive/archive?path=/tmp",
            body: tarEntry(name: "file", content: "rejected")))
    #expect(response.status == 409)
    #expect(await runtime.stoppedArchiveCount == 0)
    await gateway.closeStreams()
}
