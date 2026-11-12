import Darwin
import Foundation
import Testing

@testable import DockAirCore

// MARK: - Fixtures

private let identityPasswd = """
    root:x:0:0:root:/root:/bin/sh
    daemon:x:2:1:daemon:/sbin:/bin/false
    alpine:x:1000:1000:Alpine:/home/alpine:/bin/sh
    broken:x:notanumber:1:Broken:/:/bin/false
    """

private let identityGroup = """
    root:x:0:
    daemon:x:1:
    alpine:x:1000:
    """

private func identities(_ passwd: String = identityPasswd, _ group: String = identityGroup) -> ArchiveIdentityTable {
    ArchiveIdentityTable(passwd: passwd, group: group)
}

private func identitiesPayload(_ passwd: String, _ group: String) -> Data {
    Data((passwd + "\0" + group).utf8)
}

/// A deterministic tar header for archives the tests feed to the gateway.
private func tarHeader(
    name: String, type: UInt8, size: Int, uid: Data, gid: Data, uname: String = "", gname: String = "",
    mode: String = "0000644"
) -> Data {
    var header = Data(repeating: 0, count: 512)
    func put(_ text: String, _ offset: Int) {
        header.replaceSubrange(offset..<offset + text.utf8.count, with: text.utf8)
    }
    put(name, 0)
    put(mode, 100)
    put(String(format: "%011o", size), 124)
    header[156] = type
    header.replaceSubrange(108..<116, with: uid)
    header.replaceSubrange(116..<124, with: gid)
    put("ustar", 257)
    if !uname.isEmpty { put(uname, 265) }
    if !gname.isEmpty { put(gname, 297) }
    for index in 148..<156 { header[index] = 32 }
    let checksum = header.reduce(0) { $0 + Int($1) }
    put(String(format: "%06o", checksum) + "\0 ", 148)
    return header
}

private func octalField(_ value: Int) -> Data { Data((String(format: "%06o", value) + "\0 ").utf8) }

/// Builds one archive entry, optionally preceded by local PAX owner records.
private func ownedEntry(
    name: String, content: String = "", type: UInt8 = 48, uid: Int = 0, gid: Int = 0,
    base256: Bool = false, pax: [String: String] = [:]
) -> Data {
    var archive = Data()
    if !pax.isEmpty {
        let body = paxBody(pax)
        archive.append(
            tarHeader(
                name: "PaxHeaders/" + name, type: 120, size: body.utf8.count, uid: octalField(0),
                gid: octalField(0)))
        archive.append(Data(body.utf8))
        archive.append(Data(repeating: 0, count: (512 - body.utf8.count % 512) % 512))
    }
    let field = base256 ? archiveNumericField : octalField
    archive.append(
        tarHeader(
            name: name, type: type, size: content.utf8.count, uid: field(uid), gid: field(gid),
            uname: type == 48 ? "builder" : "", gname: type == 48 ? "staff" : "",
            mode: type == 53 ? "0000755" : "0000644"))
    archive.append(Data(content.utf8))
    archive.append(Data(repeating: 0, count: (512 - content.utf8.count % 512) % 512))
    return archive
}

private func tarArchive(_ entries: [Data]) -> Data {
    var data = entries.reduce(Data(), +)
    data.append(Data(repeating: 0, count: 1024))
    return data
}

private func paxBody(_ records: [String: String]) -> String {
    var body = ""
    for (key, value) in records.sorted(by: { $0.key < $1.key }) {
        let record = key + "=" + value
        var total = record.utf8.count + 3
        while true {
            let candidate = String(total).utf8.count + record.utf8.count + 2
            if candidate == total { break }
            total = candidate
        }
        body += String(total) + " " + record + "\n"
    }
    return body
}

private func stagedDirectory(_ directory: String) throws -> String {
    let staged = directory + "/staged-" + newID()
    try privateDirectory(staged)
    try FileManager.default.createDirectory(
        atPath: staged + "/dir", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    try Data("payload".utf8).write(to: URL(fileURLWithPath: staged + "/file"))
    try Data("nested".utf8).write(to: URL(fileURLWithPath: staged + "/dir/nested"))
    try Data("long".utf8).write(to: URL(fileURLWithPath: staged + "/" + longName))
    return staged
}

private let longName = String(repeating: "n", count: 140)

/// Repacks staged files exactly like the gateway, so the rewrite is exercised
/// against real host tar output rather than hand-built headers.
private func repack(_ staged: String, in directory: String) async throws -> String {
    let archive = directory + "/repacked-" + newID() + ".tar"
    let paths = directory + "/paths-" + newID()
    let names = ["./dir", "./dir/nested", "./file", "./" + longName].sorted()
    try Data(names.map { $0 + "\0" }.joined().utf8).write(to: URL(fileURLWithPath: paths))
    _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(
        [
            "--format=pax", "--no-xattrs", "--no-acls", "--no-fflags", "--no-mac-metadata", "-cf", archive,
            "-C", staged, "--no-recursion", "--null", "-T", paths,
        ], timeout: .seconds(30))
    return archive
}

/// Reads ownership back out of an archive with the production reader.
private func owners(in archive: Data, directory: String) throws -> [String: ArchiveOwner] {
    let extracted = directory + "/unpacked-" + newID()
    try privateDirectory(extracted)
    return try extractBuild(archive, to: extracted, collectOwnership: true).owners
}

private func rawHeaderFields(_ archive: Data, name: String) -> (uid: Int, gid: Int, uname: Data, gname: Data)? {
    var offset = 0
    while offset + 512 <= archive.count {
        let header = archive.subdata(in: offset..<offset + 512)
        if header.allSatisfy({ $0 == 0 }) { return nil }
        let size = try? archiveHeaderNumber(header, 124..<136, allowBase256: true)
        let entry = String(decoding: header[0..<100].prefix { $0 != 0 }, as: UTF8.self)
        let type = header[156]
        if type != 120, type != 103, entry == name {
            return (
                try! archiveHeaderNumber(header, 108..<116, allowBase256: true),
                try! archiveHeaderNumber(header, 116..<124, allowBase256: true),
                header[265..<297], header[297..<329]
            )
        }
        offset += 512 + ((size ?? 0) + 511) / 512 * 512
    }
    return nil
}

private func ownershipFixture(_ directory: String, user: String? = nil) async throws -> (Gateway, FixtureRuntime) {
    let (gateway, runtime) = try await archiveFixture(directory)
    if let user {
        let store = await gateway.store
        let record = try store.container("archive")
        try store.update { $0.containers[record.id]?.config["User"] = .string(user) }
    }
    return (gateway, runtime)
}

private func stoppedOwnershipFixture(
    _ directory: String, user: String
) async throws -> (Gateway, FixtureRuntime, FixtureArchiveSession) {
    let (gateway, runtime) = try await ownershipFixture(directory, user: user)
    var native = try await runtime.container("archive")
    native["status"]["state"] = "stopped"
    await runtime.replaceSnapshot("archive", with: native)
    let session = FixtureArchiveSession()
    await runtime.useStoppedArchive(session)
    return (gateway, runtime, session)
}

private func importScripts(_ requests: [JSON]) -> [String] {
    requests.compactMap { request in
        let command = request["Cmd"].strings
        return command.count > 3 && command[3] == "dockair-archive-import" ? command[2] : nil
    }
}

private func identityRequests(_ requests: [JSON]) -> [JSON] {
    requests.filter { request in
        let command = request["Cmd"].strings
        return command.count > 3 && command[3] == "dockair-archive-identities"
    }
}

private func uploadPut(_ gateway: Gateway, _ query: String, _ archive: Data) async -> Response {
    await gateway.handle(
        try! Request(method: "PUT", uri: "/containers/archive/archive" + query, body: archive))
}

// MARK: - Account resolution

@Test func archiveOwnershipResolvesMobyUserContract() throws {
    let table = identities()
    #expect(try table.owner(for: "0") == ArchiveOwner(uid: 0, gid: 0))
    #expect(try table.owner(for: "root") == ArchiveOwner(uid: 0, gid: 0))
    #expect(try table.owner(for: "1000") == ArchiveOwner(uid: 1000, gid: 1000))
    #expect(try table.owner(for: "alpine") == ArchiveOwner(uid: 1000, gid: 1000))
    // An unknown numeric UID keeps group 0; the primary group is best effort.
    #expect(try table.owner(for: "12345") == ArchiveOwner(uid: 12345, gid: 0))
    #expect(try table.owner(for: "2") == ArchiveOwner(uid: 2, gid: 1))
    // Explicit groups override the primary group by ID or by name.
    #expect(try table.owner(for: "alpine:2") == ArchiveOwner(uid: 1000, gid: 2))
    #expect(try table.owner(for: "alpine:daemon") == ArchiveOwner(uid: 1000, gid: 1))
    #expect(try table.owner(for: "1000:root") == ArchiveOwner(uid: 1000, gid: 0))
    // Empty components default to root, like `docker run --user`.
    #expect(try table.owner(for: ":33") == ArchiveOwner(uid: 0, gid: 33))
    #expect(try table.owner(for: "1000:") == ArchiveOwner(uid: 1000, gid: 1000))
    #expect(try table.owner(for: ":") == ArchiveOwner(uid: 0, gid: 0))
    // A malformed account line is skipped rather than trusted.
    #expect(throws: APIError.self) { try table.owner(for: "broken") }
}

@Test func archiveOwnershipRejectsUnresolvedAndMalformedAccounts() throws {
    let table = identities()
    for user in [
        "ghost", "1000:ghostgroup", "-1", "+1000", " 1000", "1_000", "0x10", "4294967295", "1000:4294967295",
        "4294967296", "9999999999",
    ] {
        #expect(throws: APIError.self, "\(user)") { try table.owner(for: user) }
    }
    // A second colon leaves a group name that cannot resolve, exactly like Moby's
    // first-colon split.
    #expect(throws: APIError.self) { try table.owner(for: "1000:1:2") }
    // Every unsigned 32-bit ID below the `chown(2)` sentinel is a usable owner.
    #expect(try table.owner(for: "2147483647") == ArchiveOwner(uid: 2_147_483_647, gid: 0))
    #expect(try table.owner(for: "4294967294") == ArchiveOwner(uid: 4_294_967_294, gid: 0))
    #expect(try table.owner(for: "0:4294967294") == ArchiveOwner(uid: 0, gid: 4_294_967_294))
}

@Test func archiveOwnershipRejectsSentinelIDsInAccountTables() throws {
    let table = identities(
        """
        sentinel:x:4294967295:0::/:/bin/sh
        gidsentinel:x:0:4294967295::/:/bin/sh
        ok:x:4294967294:4294967294::/:/bin/sh
        """,
        """
        sentinel:x:4294967295:
        ok:x:4294967294:
        """)
    // A line carrying the sentinel is not trusted at all, so the account fails
    // closed instead of resolving to an owner no file can have.
    #expect(throws: APIError.self) { try table.owner(for: "sentinel") }
    #expect(throws: APIError.self) { try table.owner(for: "gidsentinel") }
    #expect(throws: APIError.self) { try table.owner(for: "ok:sentinel") }
    #expect(try table.owner(for: "ok") == ArchiveOwner(uid: 4_294_967_294, gid: 4_294_967_294))
}

@Test func archiveOwnershipValidatesLinuxIDRange() {
    #expect(ArchiveOwner(uid: 0, gid: 0) != nil)
    #expect(ArchiveOwner(uid: 4_294_967_294, gid: 4_294_967_294) != nil)
    // `(uid_t)-1`/`(gid_t)-1` is the chown sentinel, never an owner.
    #expect(ArchiveOwner(uid: 4_294_967_295, gid: 0) == nil)
    #expect(ArchiveOwner(uid: 0, gid: 4_294_967_295) == nil)
    #expect(ArchiveOwner(uid: -1, gid: 0) == nil)
    #expect(ArchiveOwner(uid: 0, gid: -1) == nil)
    #expect(ArchiveOwner(uid: 4_294_967_296, gid: 0) == nil)
}

// MARK: - Input ownership parsing

@Test func extractBuildRecordsPerEntryOwners() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let archive = tarArchive([
        ownedEntry(name: "./file", content: "payload", uid: 33, gid: 44),
        ownedEntry(name: "./dir/", type: 53, uid: 1000, gid: 1001),
        ownedEntry(name: "./dir/nested", content: "n", uid: 7, gid: 8),
        ownedEntry(name: "./pax", content: "p", uid: 1, gid: 2, pax: ["uid": "65534", "gid": "65535", "uname": "x"]),
        ownedEntry(name: "./big", content: "b", uid: 3_000_000, gid: 4_000_000, base256: true),
    ])
    let extraction = try extractBuild(archive, to: directory, collectOwnership: true)
    let recorded = extraction.owners
    #expect(recorded["file"] == ArchiveOwner(uid: 33, gid: 44))
    #expect(recorded["dir"] == ArchiveOwner(uid: 1000, gid: 1001))
    #expect(recorded["dir/nested"] == ArchiveOwner(uid: 7, gid: 8))
    // Local PAX records override the USTAR fields.
    #expect(recorded["pax"] == ArchiveOwner(uid: 65534, gid: 65535))
    // Base-256 headers carry IDs beyond six octal digits.
    #expect(recorded["big"] == ArchiveOwner(uid: 3_000_000, gid: 4_000_000))
    // The destination directory keeps its own metadata.
    #expect(recorded[""] == nil)
    // Normal builds never pay for ownership bookkeeping.
    let plain = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: plain) }
    #expect(try extractBuild(archive, to: plain, collectOwnership: false).owners.isEmpty)
}

@Test func extractBuildReportsSynthesizedParentDirectories() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    // The client lists one child and one explicit directory; the parents in
    // between exist only because the staging had to hold the child.
    let archive = tarArchive([
        ownedEntry(name: "./a/b/child", content: "c", uid: 5, gid: 6),
        ownedEntry(name: "./declared/only/", type: 53, uid: 7, gid: 8),
        ownedEntry(name: "./declared/only/leaf", content: "l", uid: 9, gid: 10),
    ])
    let extraction = try extractBuild(archive, to: directory, collectOwnership: true)
    #expect(extraction.impliedDirectories == Set(["a", "a/b", "declared"]))
    // An explicit entry is never implied, even when a parent had to be invented.
    #expect(!extraction.impliedDirectories.contains("declared/only"))
    #expect(extraction.owners["declared/only"] == ArchiveOwner(uid: 7, gid: 8))
    // A directory declared after a file needed it is explicit as well.
    let late = tarArchive([
        ownedEntry(name: "./late/file", content: "f", uid: 1, gid: 2),
        ownedEntry(name: "./late/", type: 53, uid: 3, gid: 4),
    ])
    let later = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: later) }
    #expect(try extractBuild(late, to: later, collectOwnership: true).impliedDirectories.isEmpty)
}

@Test func extractBuildRejectsMalformedOwnerFields() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    var nonOctal = tarHeader(name: "./file", type: 48, size: 0, uid: Data("000abc\0 ".utf8), gid: octalField(0))
    nonOctal.append(Data(repeating: 0, count: 1024))
    var negative = tarHeader(
        name: "./file", type: 48, size: 0, uid: Data(repeating: 0, count: 8), gid: octalField(0))
    negative[108] = 0xff
    negative[115] = 0x01
    try archiveSetChecksum(&negative)
    negative.append(Data(repeating: 0, count: 1024))
    let cases: [Data] = [
        tarArchive([nonOctal]),
        tarArchive([negative]),
        tarArchive([ownedEntry(name: "./file", content: "x", pax: ["uid": "99999999999999"])]),
        tarArchive([ownedEntry(name: "./file", content: "x", pax: ["gid": "-5"])]),
        tarArchive([ownedEntry(name: "./file", content: "x", pax: ["uid": "0x10"])]),
        // The `(id_t)-1` chown sentinel is never a valid owner, in any encoding.
        tarArchive([ownedEntry(name: "./file", content: "x", uid: 4_294_967_295, base256: true)]),
        tarArchive([ownedEntry(name: "./file", content: "x", gid: 4_294_967_295, base256: true)]),
        tarArchive([ownedEntry(name: "./file", content: "x", pax: ["uid": "4294967295"])]),
        tarArchive([ownedEntry(name: "./file", content: "x", pax: ["gid": "4294967295"])]),
    ]
    for archive in cases {
        #expect(throws: APIError.self) { try extractBuild(archive, to: directory, collectOwnership: true) }
    }
    // The highest usable ID is still accepted.
    let highest = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: highest) }
    let maximum = try extractBuild(
        tarArchive([ownedEntry(name: "./file", content: "x", uid: 4_294_967_294, gid: 4_294_967_294, base256: true)]),
        to: highest, collectOwnership: true)
    #expect(maximum.owners["file"] == ArchiveOwner(uid: 4_294_967_294, gid: 4_294_967_294))
}

// MARK: - Generated archive rewriting

@Test func rewriteArchiveOwnershipRewritesOnlyGeneratedOwnerFields() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let staged = try stagedDirectory(directory)
    let source = try await repack(staged, in: directory)
    let rewritten = directory + "/rewritten.tar"
    let expected: [String: ArchiveOwner] = [
        "file": ArchiveOwner(uid: 1500, gid: 1600)!,
        "dir": ArchiveOwner(uid: 1700, gid: 0)!,
        "dir/nested": ArchiveOwner(uid: 1_800_000, gid: 2_200_000)!,
        longName: ArchiveOwner(uid: 1900, gid: 2000)!,
    ]
    try rewriteArchiveOwnership(from: source, to: rewritten, ownership: .perEntry, owners: expected)
    let result = try owners(in: Data(contentsOf: URL(fileURLWithPath: rewritten)), directory: directory)
    #expect(result["file"] == expected["file"])
    #expect(result["dir"] == expected["dir"])
    #expect(result["dir/nested"] == expected["dir/nested"])
    // A path the client archive never listed is a bug, not a root-owned entry.
    #expect(result[longName] == expected[longName])
    // A guest tar must not chown by the gateway's own account names.
    let file = try #require(rawHeaderFields(try Data(contentsOf: URL(fileURLWithPath: rewritten)), name: "./file"))
    #expect(file.uid == 1500)
    #expect(file.gid == 1600)
    #expect(file.uname.allSatisfy { $0 == 0 } && file.gname.allSatisfy { $0 == 0 })
    // A fixed owner applies to every entry, including base-256 large IDs.
    let fixed = ArchiveOwner(uid: 2_200_000, gid: 3_000_000)!
    try rewriteArchiveOwnership(from: source, to: directory + "/fixed.tar", ownership: .fixed(fixed), owners: [:])
    let fixedOwners = try owners(
        in: Data(contentsOf: URL(fileURLWithPath: directory + "/fixed.tar")), directory: directory)
    #expect(Set(fixedOwners.values.map { $0 }) == [fixed])
    #expect(fixedOwners[longName] == fixed)
    #expect(Set(fixedOwners.keys) == Set(["dir", "dir/nested", "file", longName]))
    // Names and payload sizes are untouched by the rewrite.
    let names = try await ProcessRunner(binary: "/usr/bin/tar").checked(["-tf", directory + "/fixed.tar"])
    let listed = Set(
        String(decoding: names, as: UTF8.self).split(separator: "\n").map {
            archiveOwnershipKey(String($0)) ?? ""
        })
    #expect(listed == Set(fixedOwners.keys))
}

@Test func rewriteArchiveOwnershipRefusesUnlistedEntries() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let staged = try stagedDirectory(directory)
    let source = try await repack(staged, in: directory)
    // `dir` was invented by the staging, so the client archive has no owner for
    // it: rewriting anyway would silently re-own an existing destination parent.
    let partial: [String: ArchiveOwner] = [
        "file": ArchiveOwner(uid: 1500, gid: 1600)!,
        "dir/nested": ArchiveOwner(uid: 1, gid: 2)!,
        longName: ArchiveOwner(uid: 3, gid: 4)!,
    ]
    #expect(throws: APIError.self) {
        try rewriteArchiveOwnership(
            from: source, to: directory + "/partial.tar", ownership: .perEntry, owners: partial)
    }
}

/// Every header in an archive, so a test can inspect all of them at once.
private func allHeaders(_ archive: Data) -> [(name: String, type: UInt8, uid: Int, gid: Int, uname: Data, gname: Data)]
{
    var headers: [(name: String, type: UInt8, uid: Int, gid: Int, uname: Data, gname: Data)] = []
    var offset = 0
    while offset + 512 <= archive.count {
        let header = archive.subdata(in: offset..<offset + 512)
        if header.allSatisfy({ $0 == 0 }) { break }
        let size = (try? archiveHeaderNumber(header, 124..<136, allowBase256: true)) ?? 0
        headers.append(
            (
                archiveHeaderName(header), header[156],
                (try? archiveHeaderNumber(header, 108..<116, allowBase256: true)) ?? -1,
                (try? archiveHeaderNumber(header, 116..<124, allowBase256: true)) ?? -1,
                header[265..<297], header[297..<329]
            ))
        offset += 512 + (size + 511) / 512 * 512
    }
    return headers
}

@Test func rewriteArchiveOwnershipSanitizesEveryGeneratedHeader() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let staged = try stagedDirectory(directory)
    let source = directory + "/host.tar"
    let paths = directory + "/host-paths"
    let names = ["./dir", "./dir/nested", "./file", "./" + longName].sorted()
    try Data(names.map { $0 + "\0" }.joined().utf8).write(to: URL(fileURLWithPath: paths))
    _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(
        [
            "--format=pax", "--no-xattrs", "--no-acls", "--no-fflags", "--no-mac-metadata", "-cf", source,
            "-C", staged, "--no-recursion", "--null", "-T", paths,
        ], timeout: .seconds(30))
    let hostHeaders = allHeaders(try Data(contentsOf: URL(fileURLWithPath: source)))
    // The long name forces the host tar to emit an extended header, so this
    // covers more than the payload records.
    #expect(hostHeaders.contains { $0.type == 120 })
    #expect(hostHeaders.contains { $0.uname.contains { $0 != 0 } || $0.gname.contains { $0 != 0 } })
    let rewritten = directory + "/fixed.tar"
    let fixed = ArchiveOwner(uid: 2_200_000, gid: 3_000_000)!
    try rewriteArchiveOwnership(from: source, to: rewritten, ownership: .fixed(fixed), owners: [:])
    let headers = allHeaders(try Data(contentsOf: URL(fileURLWithPath: rewritten)))
    #expect(!headers.isEmpty)
    // No generated header, of any type, may name a host account.
    #expect(headers.allSatisfy { $0.uname.allSatisfy { $0 == 0 } })
    #expect(headers.allSatisfy { $0.gname.allSatisfy { $0 == 0 } })
    #expect(
        headers.allSatisfy {
            (0...ArchiveOwner.maximumID).contains($0.uid) && $0.uid != ArchiveOwner.sentinelID
                && (0...ArchiveOwner.maximumID).contains($0.gid) && $0.gid != ArchiveOwner.sentinelID
        })
    // Extended headers own nothing; payload records carry the fixed owner.
    #expect(headers.filter { $0.type == 120 }.allSatisfy { $0.uid == 0 && $0.gid == 0 })
    #expect(headers.filter { $0.type != 120 }.allSatisfy { $0.uid == fixed.uid && $0.gid == fixed.gid })
    // The host account must not survive in the payload headers either.
    let host = try #require(rawHeaderFields(try Data(contentsOf: URL(fileURLWithPath: source)), name: "./file"))
    #expect(host.uid == Int(getuid()))
    let payload = try #require(rawHeaderFields(try Data(contentsOf: URL(fileURLWithPath: rewritten)), name: "./file"))
    #expect(payload.uid == fixed.uid && payload.gid == fixed.gid)
    #expect(payload.uname.allSatisfy { $0 == 0 } && payload.gname.allSatisfy { $0 == 0 })
}

@Test func rewriteArchiveOwnershipDetectsTruncatedInputStreams() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let truncated = directory + "/truncated.tar"
    var data = tarHeader(name: "./file", type: 48, size: 4096, uid: octalField(0), gid: octalField(0))
    data.append(Data(repeating: 0x41, count: 512))
    try data.write(to: URL(fileURLWithPath: truncated))
    #expect(throws: APIError.self) {
        try rewriteArchiveOwnership(
            from: truncated, to: directory + "/out.tar", ownership: .perEntry, owners: [:])
    }
}

// MARK: - Gateway behavior

@Test func archiveCopyUIDGIDUsesConfiguredUserNotIncomingOwner() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, runtime) = try await ownershipFixture(directory, user: "alpine")
    await runtime.archiveResult("identities", data: identitiesPayload(identityPasswd, identityGroup))
    let response = await uploadPut(
        gateway, "?path=/tmp&copyUIDGID=1",
        tarArchive([ownedEntry(name: "./file", content: "payload", uid: 33, gid: 44)]))
    #expect(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
    let uploads = await runtime.archiveUploads
    try #require(uploads.count == 2)
    let recorded = try owners(in: uploads[1], directory: directory)
    #expect(recorded["file"] == ArchiveOwner(uid: 1000, gid: 1000))
    // Import restores the numeric IDs we wrote instead of discarding ownership.
    let scripts = importScripts(await runtime.archiveRequests)
    #expect(scripts.count == 1)
    #expect(!scripts[0].contains("--no-same-owner"))
    #expect(
        await runtime.archiveRequests.allSatisfy {
            $0["Cmd"].strings.contains("/tmp") || identityRequests([$0]).count == 1
        })
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).allSatisfy { !$0.hasPrefix("archive-") })
    await gateway.closeStreams()
}

@Test func archiveCopyUIDGIDKeepsIncomingOwnersWithoutConfiguredUser() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, runtime) = try await ownershipFixture(directory)
    let response = await uploadPut(
        gateway, "?path=/tmp&copyUIDGID=true",
        tarArchive([
            ownedEntry(name: "./file", content: "payload", uid: 33, gid: 44),
            ownedEntry(name: "./dir/", type: 53, uid: 65534, gid: 65534),
            ownedEntry(name: "./dir/nested", content: "n", uid: 3_000_000, gid: 4_000_000, base256: true),
        ]))
    #expect(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
    let uploads = await runtime.archiveUploads
    try #require(uploads.count == 2)
    let recorded = try owners(in: uploads[1], directory: directory)
    #expect(recorded["file"] == ArchiveOwner(uid: 33, gid: 44))
    #expect(recorded["dir"] == ArchiveOwner(uid: 65534, gid: 65534))
    #expect(recorded["dir/nested"] == ArchiveOwner(uid: 3_000_000, gid: 4_000_000))
    // No account database is consulted when the container has no configured user.
    #expect(identityRequests(await runtime.archiveRequests).isEmpty)
    #expect(!(importScripts(await runtime.archiveRequests).first ?? "--no-same-owner").contains("--no-same-owner"))
    await gateway.closeStreams()
}

@Test func archiveCopyUIDGIDResolvesNamedUserFromStoppedTarget() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, runtime, session) = try await stoppedOwnershipFixture(directory, user: "alice:staff")
    await runtime.archiveResult(
        "identities",
        data: identitiesPayload(
            "root:x:0:0:root:/root:/bin/sh\nalice:x:1001:1002::/home/alice:/bin/sh\n", "staff:x:50:\n"))
    let response = await uploadPut(
        gateway, "?path=/tmp&copyUIDGID=1", tarArchive([ownedEntry(name: "./file", content: "payload")]))
    #expect(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
    let request = try #require(identityRequests(await runtime.archiveRequests).first)
    // The account database comes from the mounted stopped target, never the host.
    #expect(request["Cmd"].strings.last == "/dockair-target")
    #expect(request["User"].string == "0:0")
    #expect(await session.commits == 1)
    #expect(await session.closes == 1)
    let uploads = await runtime.archiveUploads
    try #require(uploads.count == 2)
    #expect(try owners(in: uploads[1], directory: directory)["file"] == ArchiveOwner(uid: 1001, gid: 50))
    await gateway.closeStreams()
}

@Test func archiveCopyUIDGIDFailsBeforeImportOnUnresolvedUsers() async throws {
    for user in ["ghost", "1000:ghostgroup", "4294967295", " 1000"] {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let (gateway, runtime) = try await ownershipFixture(directory, user: user)
        await runtime.archiveResult("identities", data: identitiesPayload(identityPasswd, identityGroup))
        let response = await uploadPut(
            gateway, "?path=/tmp&copyUIDGID=1", tarArchive([ownedEntry(name: "./file", content: "payload")]))
        #expect(response.status == 400, "\(user)")
        #expect(importScripts(await runtime.archiveRequests).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory).allSatisfy { !$0.hasPrefix("archive-") })
        await gateway.closeStreams()
    }
}

@Test func archiveCopyUIDGIDRejectsMalformedOwnershipBeforeImport() async throws {
    for archive in [
        tarArchive([ownedEntry(name: "./file", content: "x", pax: ["uid": "not-a-number"])]),
        tarArchive([ownedEntry(name: "./file", content: "x", pax: ["gid": "99999999999"])]),
        tarArchive([ownedEntry(name: "../escape", content: "x", uid: 5, gid: 6)]),
        tarArchive([ownedEntry(name: "./file", content: "x", type: 50)]),
    ] {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let (gateway, runtime) = try await ownershipFixture(directory)
        let response = await uploadPut(gateway, "?path=/tmp&copyUIDGID=1", archive)
        #expect(response.status >= 400)
        #expect(importScripts(await runtime.archiveRequests).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory).allSatisfy { !$0.hasPrefix("archive-") })
        await gateway.closeStreams()
    }
}

@Test func archiveWithoutCopyUIDGIDKeepsExistingImportBehavior() async throws {
    for query in ["?path=/tmp", "?path=/tmp&copyUIDGID=0", "?path=/tmp&copyUIDGID=false"] {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let (gateway, runtime) = try await ownershipFixture(directory, user: "alpine")
        let response = await uploadPut(
            gateway, query, tarArchive([ownedEntry(name: "./file", content: "payload", uid: 33, gid: 44)]))
        #expect(response.status == 200, "\(query)")
        let scripts = importScripts(await runtime.archiveRequests)
        #expect(scripts.count == 1)
        #expect(scripts[0].contains("--no-same-owner"))
        // Host ownership from the repack is untouched when nothing was requested.
        let uploads = await runtime.archiveUploads
        try #require(uploads.count == 2)
        let header = try #require(rawHeaderFields(uploads[1], name: "./file"))
        #expect(header.uid == Int(getuid()))
        #expect(identityRequests(await runtime.archiveRequests).isEmpty)
        await gateway.closeStreams()
    }
}

@Test func archiveCopyUIDGIDPreservesCancellationAndCleanup() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, runtime) = try await ownershipFixture(directory, user: "alpine")
    await runtime.archiveResult("identities", data: identitiesPayload(identityPasswd, identityGroup))
    let body = tarArchive([ownedEntry(name: "./file", content: "payload")])
    let task = Task {
        await gateway.handle(
            try Request(method: "PUT", uri: "/containers/archive/archive?path=/tmp&copyUIDGID=1", body: body))
    }
    task.cancel()
    _ = try await task.value
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).allSatisfy { !$0.hasPrefix("archive-") })
    await gateway.closeStreams()
}

@Test func archiveCopyUIDGIDFailsClosedOnUnreadableGuestDatabase() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, runtime) = try await ownershipFixture(directory, user: "alpine")
    // Exit 47 means the database exists but could not be read, which is not the
    // same as an absent one: nothing may be imported under a guessed owner.
    await runtime.archiveResult("identities", code: 47)
    let response = await uploadPut(
        gateway, "?path=/tmp&copyUIDGID=1", tarArchive([ownedEntry(name: "./file", content: "payload")]))
    #expect(response.status == 500)
    #expect(importScripts(await runtime.archiveRequests).isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory).allSatisfy { !$0.hasPrefix("archive-") })
    await gateway.closeStreams()
}

// MARK: - Staged parent directories

@Test func archiveUploadOmitsSynthesizedParentDirectories() async throws {
    let cases: [(query: String, user: String?, owner: ArchiveOwner?)] = [
        // Without copyUIDGID the host repack is forwarded as-is and the guest
        // import keeps discarding ownership, so only the missing parents matter.
        ("?path=/tmp", nil, nil),
        ("?path=/tmp&copyUIDGID=1", nil, ArchiveOwner(uid: 33, gid: 44)!),
        ("?path=/tmp&copyUIDGID=1", "alpine", ArchiveOwner(uid: 1000, gid: 1000)!),
    ]
    for (query, user, owner) in cases {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let (gateway, runtime) = try await ownershipFixture(directory, user: user)
        await runtime.archiveResult("identities", data: identitiesPayload(identityPasswd, identityGroup))
        // The client lists only the leaf. `parent` and `parent/child` exist in
        // the staging area but were never described by the client archive.
        let response = await uploadPut(
            gateway, query,
            tarArchive([ownedEntry(name: "./parent/child/deep", content: "payload", uid: 33, gid: 44)]))
        #expect(response.status == 200, "\(query): \(String(decoding: response.body, as: UTF8.self))")
        let uploads = await runtime.archiveUploads
        try #require(uploads.count == 2)
        // No invented directory may reach the guest, not even as a preflight check.
        #expect(String(decoding: uploads[0], as: UTF8.self) == "f:./parent/child/deep\n")
        let payload = directory + "/payload.tar"
        try uploads[1].write(to: URL(fileURLWithPath: payload))
        let names = try await ProcessRunner(binary: "/usr/bin/tar").checked(["-tf", payload])
        #expect(String(decoding: names, as: UTF8.self) == "./parent/child/deep\n")
        let headers = allHeaders(uploads[1])
        // The host tar may add an extended header for the file; no header may
        // describe a directory the client never listed.
        #expect(!headers.contains { $0.type != 120 && $0.name != "./parent/child/deep" })
        if let owner {
            #expect(headers.filter { $0.type != 120 }.allSatisfy { $0.uid == owner.uid && $0.gid == owner.gid })
            #expect(headers.filter { $0.type == 120 }.allSatisfy { $0.uid == 0 && $0.gid == 0 })
            #expect(headers.allSatisfy { $0.uname.allSatisfy { $0 == 0 } && $0.gname.allSatisfy { $0 == 0 } })
        } else {
            #expect(headers.filter { $0.type != 120 }.allSatisfy { $0.uid == Int(getuid()) })
        }
        // An existing destination parent keeps its own metadata and inode.
        let existing = directory + "/existing"
        try privateDirectory(existing)
        try FileManager.default.createDirectory(
            atPath: existing + "/parent/child", withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o750])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o750], ofItemAtPath: existing + "/parent/child")
        var before = stat()
        #expect(lstat(existing + "/parent/child", &before) == 0)
        try extractBuild(uploads[1], to: existing)
        var kept = stat()
        #expect(lstat(existing + "/parent/child", &kept) == 0)
        #expect(kept.st_ino == before.st_ino)
        #expect(kept.st_mode & 0o777 == 0o750)
        #expect(try String(contentsOfFile: existing + "/parent/child/deep", encoding: .utf8) == "payload")
        // A missing parent is left to the guest tar, exactly like Moby.
        let missing = directory + "/missing"
        try privateDirectory(missing)
        try extractBuild(uploads[1], to: missing)
        var created = stat()
        #expect(lstat(missing + "/parent/child", &created) == 0)
        #expect(created.st_mode & S_IFMT == S_IFDIR)
        #expect(try String(contentsOfFile: missing + "/parent/child/deep", encoding: .utf8) == "payload")
        await gateway.closeStreams()
    }
}

// MARK: - Guest identity script

/// A root with a private toy account database: no host account is involved.
private func toyRoot(_ directory: String) throws -> String {
    let root = directory + "/root-" + newID()
    try privateDirectory(root + "/etc")
    try Data("toyuser:x:4242:4343::/home/toyuser:/bin/sh\n".utf8).write(
        to: URL(fileURLWithPath: root + "/etc/passwd"))
    try Data("toygroup:x:4343:\n".utf8).write(to: URL(fileURLWithPath: root + "/etc/group"))
    return root
}

private func runIdentitiesScript(_ root: String, environment: [String: String]? = nil) async throws -> CommandResult {
    try await ProcessRunner(binary: "/bin/sh", environment: environment).run(
        ["-c", archiveIdentitiesScript, "dockair-archive-identities", root], timeout: .seconds(30))
}

@Test func archiveIdentitiesScriptReadsOnlyTheTargetRoot() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let root = try toyRoot(directory)
    let result = try await runIdentitiesScript(root)
    #expect(result.code == 0)
    #expect(
        result.stdout
            == Data("toyuser:x:4242:4343::/home/toyuser:/bin/sh\n\u{0}toygroup:x:4343:\n".utf8))
    // An absent database is not an error: a numeric `Config.User` still resolves.
    let absent = directory + "/absent"
    try privateDirectory(absent)
    let empty = try await runIdentitiesScript(absent)
    #expect(empty.code == 0)
    #expect(empty.stdout == Data([0]))
}

@Test func archiveIdentitiesScriptRefusesSymlinkedAccountPaths() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    // A decoy database standing in for the helper image's own accounts.
    let decoy = try toyRoot(directory)
    let linkedRoot = directory + "/linked-root"
    try FileManager.default.createSymbolicLink(atPath: linkedRoot, withDestinationPath: decoy)
    let linkedEtc = directory + "/linked-etc"
    try privateDirectory(linkedEtc)
    try FileManager.default.createSymbolicLink(atPath: linkedEtc + "/etc", withDestinationPath: decoy + "/etc")
    let linkedPasswd = try toyRoot(directory)
    try FileManager.default.removeItem(atPath: linkedPasswd + "/etc/passwd")
    try FileManager.default.createSymbolicLink(
        atPath: linkedPasswd + "/etc/passwd", withDestinationPath: decoy + "/etc/passwd")
    let linkedGroup = try toyRoot(directory)
    try FileManager.default.removeItem(atPath: linkedGroup + "/etc/group")
    try FileManager.default.createSymbolicLink(
        atPath: linkedGroup + "/etc/group", withDestinationPath: decoy + "/etc/group")
    for root in [linkedRoot, linkedEtc, linkedPasswd, linkedGroup] {
        let result = try await runIdentitiesScript(root)
        #expect(result.code == 45, "\(root)")
        // Nothing from the decoy database may be reported.
        #expect(result.stdout.isEmpty, "\(root)")
    }
}

@Test func archiveIdentitiesScriptFailsBeforeImportOnUnusableDatabases() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    // `etc` is not a directory, so the database cannot live there.
    let fileEtc = directory + "/file-etc"
    try privateDirectory(fileEtc)
    try Data().write(to: URL(fileURLWithPath: fileEtc + "/etc"))
    let unusable = try await runIdentitiesScript(fileEtc)
    #expect(unusable.code == 47)
    // A database that is not a regular file is refused, never skipped.
    let directoryPasswd = try toyRoot(directory)
    try FileManager.default.removeItem(atPath: directoryPasswd + "/etc/passwd")
    try privateDirectory(directoryPasswd + "/etc/passwd")
    let notAFile = try await runIdentitiesScript(directoryPasswd)
    #expect(notAFile.code == 45)
    // A target root that is not mounted is not a root without accounts.
    let missingRoot = try await runIdentitiesScript(directory + "/not-mounted")
    #expect(missingRoot.code == 47)
    // A swallowed read error must abort instead of reporting an absent database.
    let tools = directory + "/tools"
    try privateDirectory(tools)
    try Data("#!/bin/sh\nexit 1\n".utf8).write(to: URL(fileURLWithPath: tools + "/cat"))
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tools + "/cat")
    let readFailure = try await runIdentitiesScript(
        try toyRoot(directory), environment: ["PATH": tools + ":/usr/bin:/bin"])
    #expect(readFailure.code == 47)
}
