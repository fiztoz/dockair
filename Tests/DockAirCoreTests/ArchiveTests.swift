import Foundation
import Testing

@testable import DockAirCore

@Test func archiveStatUsesDockerModeBitsAndLiteralPaths() throws {
    let info = try dockerArchiveStat(Data("41ed\n4096\n1700000000\n".utf8), path: "/tmp/files/")
    #expect(info["name"].string == "files")
    #expect(info["mode"].int == 2_147_484_141)
    #expect(info["size"].int == 4096)
    #expect(info["mtime"].string == "2023-11-14T22:13:20Z")
    #expect(try containerArchivePath("tmp/a/.") == "/tmp/a/.")
    #expect(try containerArchivePath("/tmp/'$(id)") == "/tmp/'$(id)")
    for path in ["", "/tmp/../etc", "/tmp/\0bad"] {
        #expect(throws: APIError.self) { try containerArchivePath(path) }
    }
    #expect(throws: APIError.self) { try dockerArchiveStat(Data("a1ff\n1\n0\n".utf8), path: "/link") }
}

func archiveFixture(_ directory: String) async throws -> (Gateway, FixtureRuntime) {
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    #expect(
        await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=archive",
                body: JSON.object(["Image": "alpine:3.22"]).data()
            )
        ).status == 201)
    var native = try await runtime.container("archive")
    native["status"]["state"] = "running"
    await runtime.replaceSnapshot("archive", with: native)
    await runtime.archiveResult("stat", data: Data("41ed\n4096\n1700000000\n".utf8))
    await runtime.archiveResult("export", data: tarEntry(name: "test", content: "download"))
    await runtime.archiveResult("preflight")
    await runtime.archiveResult("import")
    return (gateway, runtime)
}

@Test func archiveRoutesProtectOwnershipAndReturnPathHeaders() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, runtime) = try await archiveFixture(directory)
    let request = try Request(method: "HEAD", uri: "/v1.45/containers/archive/archive?path=/tmp")
    let response = await gateway.handle(request)
    #expect(response.status == 200)
    #expect(response.body.isEmpty && response.stream == nil)
    let encoded = try #require(response.headers["X-Docker-Container-Path-Stat"])
    #expect(try JSON.decode(#require(Data(base64Encoded: encoded)))["name"].string == "tmp")
    let command = try #require(await runtime.archiveRequests.first)
    #expect(command["User"].string == "0:0")
    #expect(command["WorkingDir"].string == "/")
    #expect(command["Cmd"].strings.last == "/tmp")
    var native = try await runtime.container("archive")
    native["configuration"]["labels"]["io.dockair.id"] = "replacement"
    await runtime.replaceSnapshot("archive", with: native)
    #expect(await gateway.handle(request).status == 409)
    #expect(await runtime.archiveRequests.count == 1)
}

@Test func archiveRejectsUnsupportedInputsBeforeImport() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, runtime) = try await archiveFixture(directory)
    for (uri, body, status) in [
        // copyUIDGID is supported now, but an empty body is still not a valid upload.
        ("?path=/tmp&copyUIDGID=1", Data(), 400),
        ("?path=/tmp&copyUIDGID=maybe", Data(), 400),
        ("?path=/tmp&noOverwriteDirNonDir=maybe", Data(), 400),
        ("?path=/tmp&unknown=1", Data(), 501),
        ("?path=/tmp", tarEntry(name: "../escape", content: "no"), 400),
        ("?path=/tmp", tarEntry(name: "link", content: "", type: 50), 501),
        ("?path=/tmp", tarEntry(name: "bad\nname", content: "no"), 501),
    ] {
        let response = await gateway.handle(
            try Request(method: "PUT", uri: "/containers/archive/archive" + uri, body: body))
        #expect(response.status == status)
    }
    #expect(await runtime.archiveRequests.allSatisfy { $0["Cmd"].strings[3] == "dockair-archive-stat" })
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).allSatisfy { !$0.hasPrefix("archive-") })
}

@Test func archiveUploadRepacksFilesAndExcludesDestinationRootMetadata() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, runtime) = try await archiveFixture(directory)
    let response = await gateway.handle(
        try Request(
            method: "PUT", uri: "/containers/archive/archive?path=/tmp&noOverwriteDirNonDir=True",
            body: tarEntry(name: "file with 'quotes'", content: "payload")))
    #expect(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
    let uploads = await runtime.archiveUploads
    #expect(uploads.count == 2)
    #expect(String(decoding: uploads[0], as: UTF8.self) == "f:./file with 'quotes'\n")
    let path = directory + "/actual.tar"
    try uploads[1].write(to: URL(fileURLWithPath: path))
    let names = try await ProcessRunner(binary: "/usr/bin/tar").checked(["-tf", path])
    #expect(String(decoding: names, as: UTF8.self) == "./file with 'quotes'\n")
    let unpacked = directory + "/unpacked"
    try privateDirectory(unpacked)
    try extractBuild(uploads[1], to: unpacked)
    #expect(try String(contentsOfFile: unpacked + "/file with 'quotes'", encoding: .utf8) == "payload")
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).allSatisfy { !$0.hasPrefix("archive-") })
}

/// Python's tarfile, as Testcontainers for Python uses it: an absolute entry name under
/// `path=/`, sent by the Kafka module before the end-of-archive blocks are written.
@Test func archiveUploadAcceptsPythonTarfileArchives() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, runtime) = try await archiveFixture(directory)
    let response = await gateway.handle(
        try Request(
            method: "PUT", uri: "/containers/archive/archive?path=/",
            body: tarEntry(name: "/usr/local/tc-start.sh", content: "echo started\n", end: false)))
    #expect(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
    let uploads = await runtime.archiveUploads
    try #require(uploads.count == 2)
    #expect(String(decoding: uploads[0], as: UTF8.self) == "f:./usr/local/tc-start.sh\n")
    let unpacked = directory + "/unpacked"
    try privateDirectory(unpacked)
    try extractBuild(uploads[1], to: unpacked)
    #expect(try String(contentsOfFile: unpacked + "/usr/local/tc-start.sh", encoding: .utf8) == "echo started\n")
}

/// `tarEntry` with an explicit mode, for directory entries the staging must be
/// able to traverse.
func tarEntryWithMode(name: String, content: String, type: UInt8, mode: String, end: Bool = true) -> Data {
    var entry = tarEntry(name: name, content: content, type: type, end: end)
    entry.replaceSubrange(100..<108, with: Data((mode + "\0").utf8))
    for index in 148..<156 { entry[index] = 32 }
    let checksum = entry[0..<512].reduce(0) { $0 + Int($1) }
    entry.replaceSubrange(148..<156, with: Data((String(format: "%06o", checksum) + "\0 ").utf8))
    return entry
}

@Test func archiveUploadKeepsExplicitDirectoriesAndOmitsStagedParents() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, runtime) = try await archiveFixture(directory)
    // `dir` is an explicit client entry; `parent` and `parent/child` only exist
    // because the staging area had to hold the leaf.
    let body =
        tarEntryWithMode(name: "dir", content: "", type: 53, mode: "0000755", end: false)
        + tarEntry(name: "dir/file", content: "payload", end: false)
        + tarEntry(name: "parent/child/leaf", content: "leaf")
    let response = await gateway.handle(
        try Request(method: "PUT", uri: "/containers/archive/archive?path=/tmp", body: body))
    #expect(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
    let uploads = await runtime.archiveUploads
    try #require(uploads.count == 2)
    let checks = Set(String(decoding: uploads[0], as: UTF8.self).split(separator: "\n").map(String.init))
    #expect(checks == Set(["d:./dir", "f:./dir/file", "f:./parent/child/leaf"]))
    let path = directory + "/actual.tar"
    try uploads[1].write(to: URL(fileURLWithPath: path))
    let names = try await ProcessRunner(binary: "/usr/bin/tar").checked(["-tf", path])
    // The explicit `dir` entry survives; the invented parents are absent.
    #expect(
        Set(String(decoding: names, as: UTF8.self).split(separator: "\n").map(String.init))
            == Set(["./dir/", "./dir/file", "./parent/child/leaf"]))
    let unpacked = directory + "/unpacked"
    try privateDirectory(unpacked)
    try extractBuild(uploads[1], to: unpacked)
    #expect(try String(contentsOfFile: unpacked + "/dir/file", encoding: .utf8) == "payload")
    #expect(try String(contentsOfFile: unpacked + "/parent/child/leaf", encoding: .utf8) == "leaf")
}

@Test func archiveDownloadWorkspaceFollowsAbandonedResponseLifetime() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, _) = try await archiveFixture(directory)
    var response: Response? = await gateway.handle(
        try Request(method: "GET", uri: "/containers/archive/archive?path=/tmp"))
    #expect(response?.status == 200 && response?.stream != nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).contains { $0.hasPrefix("archive-") })
    response = nil
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).allSatisfy { !$0.hasPrefix("archive-") })
}

@Test func archiveMissingStoppedAndGuestFailuresAreExplicit() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, runtime) = try await archiveFixture(directory)
    let request = try Request(method: "GET", uri: "/containers/archive/archive?path=/missing")
    for (code, status) in [(44, 404), (45, 501), (46, 501), (1, 500)] {
        await runtime.archiveResult("stat", code: Int32(code))
        #expect(await gateway.handle(request).status == status)
    }
    var native = try await runtime.container("archive")
    native["status"]["state"] = "stopped"
    await runtime.replaceSnapshot("archive", with: native)
    #expect(await gateway.handle(request).status == 501)
    try await runtime.delete("archive", force: true)
    #expect(await gateway.handle(request).status == 404)
}
