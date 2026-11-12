import Foundation
import Testing

@testable import DockAirCore

// Real-guest ownership assertions for `copyUIDGID`.
//
// `ArchiveOwnershipTests` proves which headers DockAir writes. It cannot prove
// that a guest tar restores those numeric owners, which is the entire point of
// `copyUIDGID`. These tests therefore upload bytes produced by a foreign
// encoder (octal, GNU base-256 and PAX, exactly what bsdtar/GNU tar emit for
// large IDs) through the real gateway and read the result back with the guest's
// own `stat`.
//
// Opt-in twice: `DOCKAIR_TEST_RUNTIME` names the installed `container` binary
// and `DOCKAIR_TEST_ARCHIVE_OWNERSHIP=1` acknowledges that one case rewrites a
// container's `/etc/passwd`. Everything is per-test private (store, gateway,
// socket, docker config) and only the already-cached `alpine:3.22` image is
// used: no pull, tag, build, prune or other shared image/cache operation.

private let archiveOwnershipEnabled =
    ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
    && ProcessInfo.processInfo.environment["DOCKAIR_TEST_ARCHIVE_OWNERSHIP"] == "1"

private let archiveOwnershipImage = "alpine:3.22"

// MARK: - Private runtime fixture

private struct OwnershipHarness: Sendable {
    let directory: String
    let runtime: NativeRuntime
    let store: Store
    let gateway: Gateway
    let server: GatewayServer
    let docker: ProcessRunner
}

private func runDocker(_ harness: OwnershipHarness, _ arguments: [String], expect: Int32 = 0) async throws
    -> String
{
    let result = try await harness.docker.run(arguments, timeout: .seconds(120))
    guard result.code == expect else {
        throw APIError(
            500,
            "docker \(arguments.joined(separator: " ")) exited \(result.code): "
                + String(decoding: result.stdout + result.stderr, as: UTF8.self))
    }
    return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Runs a docker command whose exit status is the value under test.
private func dockerStatus(_ harness: OwnershipHarness, _ arguments: [String]) async throws -> Int32 {
    try await harness.docker.run(arguments, timeout: .seconds(120)).code
}

/// `uid:gid` of a guest path, read by the guest itself.
private func guestOwner(_ harness: OwnershipHarness, _ name: String, _ path: String) async throws -> String {
    try await runDocker(harness, ["exec", "--user", "0", name, "stat", "-c", "%u:%g", path])
}

private func guestMode(_ harness: OwnershipHarness, _ name: String, _ path: String) async throws -> String {
    try await runDocker(harness, ["exec", "--user", "0", name, "stat", "-c", "%a", path])
}

private func guestContent(_ harness: OwnershipHarness, _ name: String, _ path: String) async throws -> String {
    try await runDocker(harness, ["exec", "--user", "0", name, "cat", path])
}

/// The identity the workload's own account database reports, learned from the
/// guest before the upload instead of assumed by the test.
private func guestIDs(_ harness: OwnershipHarness, _ name: String, account: String) async throws -> String {
    let text = try await runDocker(
        harness, ["exec", "--user", "0", name, "sh", "-c", "id -u \(account); id -g \(account)"])
    return text.split(separator: "\n").joined(separator: ":")
}

private func waitForOwnershipState(_ harness: OwnershipHarness, _ name: String, _ state: String) async throws {
    for _ in 0..<200 {
        if try await harness.runtime.container(name)["status"]["state"].string == state { return }
        try await Task.sleep(for: .milliseconds(50))
    }
    throw APIError(500, "container \(name) did not reach \(state)")
}

/// Each container gets a unique, exact name so cleanup can never be a prefix hunt.
private func startOwnershipContainer(_ harness: OwnershipHarness, tag: String, user: String?) async throws
    -> String
{
    let name = "dockair-own-" + tag + "-" + newID().prefix(10)
    var arguments = [
        "create", "--pull=never", "--name", name, "--cpus", "1", "--memory", "256m", "--network", "none",
    ]
    if let user { arguments += ["--user", user] }
    arguments += [archiveOwnershipImage, "sleep", "300"]
    _ = try await runDocker(harness, arguments)
    _ = try await runDocker(harness, ["start", name])
    try await waitForOwnershipState(harness, name, "running")
    return name
}

private func putOwnedArchive(
    _ harness: OwnershipHarness, _ name: String, into path: String, archive: Data
) async throws -> Response {
    let request = try Request(
        method: "PUT", uri: "/containers/\(name)/archive?path=\(path)&copyUIDGID=1", body: archive)
    return await harness.gateway.handle(request)
}

private func describe(_ response: Response) -> String {
    "\(response.status) \(String(decoding: response.body, as: UTF8.self))"
}

/// Deletes only the containers this fixture created: the store is private, and a
/// native container is removed only when it still carries the matching
/// `io.dockair.id` label, so a foreign container is never touched.
private func removeOwnedContainers(_ harness: OwnershipHarness) async {
    let owned = harness.store.snapshot().containers
    guard !owned.isEmpty else { return }
    guard let natives = try? await harness.runtime.containers() else { return }
    for native in natives {
        let label = native["configuration"]["labels"]["io.dockair.id"].string
        let name = native["id"].string
        guard owned[label]?.runtimeName == name, !name.isEmpty else { continue }
        try? await harness.runtime.delete(name, force: true)
    }
}

/// Awaited on both paths: a thrown expectation must not leave a VM or a temp
/// directory behind.
private func closeOwnershipHarness(_ harness: OwnershipHarness) async {
    await harness.server.stop()
    await removeOwnedContainers(harness)
    try? FileManager.default.removeItem(atPath: harness.directory)
}

private func withOwnershipHarness(
    _ tag: String, _ body: (OwnershipHarness) async throws -> Void
) async throws {
    let runtime = try await NativeRuntime()
    // Fail before creating a gateway on a cache miss; never download a workload.
    _ = try await runtime.image(archiveOwnershipImage)
    let docker = try executablePath("docker")
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + directory + "/docker.sock"
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let harness = OwnershipHarness(
        directory: directory, runtime: runtime, store: store, gateway: gateway, server: server,
        docker: ProcessRunner(binary: docker, environment: environment))
    do {
        try await body(harness)
    } catch {
        await closeOwnershipHarness(harness)
        throw error
    }
    await closeOwnershipHarness(harness)
}

// MARK: - Foreign tar encoder

/// One client entry, encoded the way bsdtar and GNU tar encode it: octal while a
/// value fits, GNU base-256 beyond that, plus local PAX records for readers that
/// prefer them. `uname`/`gname` are deliberately left empty: a privileged guest
/// tar resolves those names with `getpwnam(3)` and would then ignore the numeric
/// owner under test.
private struct ForeignTarEntry {
    var name: String
    var type: UInt8 = UInt8(ascii: "0")
    var content: String = ""
    var uid: Int = 0
    var gid: Int = 0
    var mode: Int = 0o644
    var pax: [(String, String)] = []
}

private func foreignField(_ value: Int, width: Int) -> Data {
    let digits = width - 1
    let maximum = (1 << (3 * digits)) - 1
    if value <= maximum {
        let text = String(value, radix: 8)
        return Data((String(repeating: "0", count: digits - text.count) + text + " ").utf8)
    }
    var bytes = Data(repeating: 0, count: width)
    var remaining = value
    for index in stride(from: width - 1, through: 0, by: -1) {
        bytes[index] = UInt8(truncatingIfNeeded: remaining)
        remaining >>= 8
    }
    bytes[0] |= 0x80
    return bytes
}

private func foreignHeader(name: String, type: UInt8, mode: Int, uid: Int, gid: Int, size: Int) -> Data {
    var header = Data(repeating: 0, count: 512)
    func put(_ text: String, _ offset: Int) {
        header.replaceSubrange(offset..<offset + text.utf8.count, with: text.utf8)
    }
    put(name, 0)
    header.replaceSubrange(100..<108, with: foreignField(mode, width: 8))
    header.replaceSubrange(108..<116, with: foreignField(uid, width: 8))
    header.replaceSubrange(116..<124, with: foreignField(gid, width: 8))
    header.replaceSubrange(124..<136, with: foreignField(size, width: 12))
    header.replaceSubrange(136..<148, with: foreignField(1_700_000_000, width: 12))
    header[156] = type
    put("ustar", 257)
    put("00", 263)
    for index in 148..<156 { header[index] = 0x20 }
    let checksum = header.reduce(0) { $0 + Int($1) }
    put(String(format: "%06o", checksum) + "\0 ", 148)
    return header
}

private func foreignPAXBody(_ records: [(String, String)]) -> Data {
    var body = ""
    for (key, value) in records {
        let record = key + "=" + value
        var total = record.utf8.count + 3
        while true {
            let candidate = String(total).utf8.count + record.utf8.count + 2
            if candidate == total { break }
            total = candidate
        }
        body += String(total) + " " + record + "\n"
    }
    return Data(body.utf8)
}

private func foreignTar(_ entries: [ForeignTarEntry]) -> Data {
    var archive = Data()
    for entry in entries {
        if !entry.pax.isEmpty {
            let body = foreignPAXBody(entry.pax)
            archive.append(
                foreignHeader(
                    name: "PaxHeaders/" + entry.name, type: 120, mode: 0o644, uid: 0, gid: 0, size: body.count))
            archive.append(body)
            archive.append(Data(repeating: 0, count: (512 - body.count % 512) % 512))
        }
        let content = Data(entry.content.utf8)
        archive.append(
            foreignHeader(
                name: entry.name, type: entry.type, mode: entry.mode, uid: entry.uid, gid: entry.gid,
                size: content.count))
        archive.append(content)
        archive.append(Data(repeating: 0, count: (512 - content.count % 512) % 512))
    }
    archive.append(Data(repeating: 0, count: 1024))
    return archive
}

// MARK: - Guest assertions

/// (a) No `Config.User`: Moby keeps the numeric owner each client entry declared.
@Test(.enabled(if: archiveOwnershipEnabled))
func nativeArchiveOwnershipKeepsIncomingIDsWithoutConfiguredUser() async throws {
    try await withOwnershipHarness("keep") { harness in
        let name = try await startOwnershipContainer(harness, tag: "keep", user: nil)
        let archive = foreignTar([
            ForeignTarEntry(name: "plain", content: "plain", uid: 33, gid: 44),
            // Above both the octal field range and 2^31: only base-256 header
            // fields can carry them, so the owner proves the guest decoded the
            // numbers itself rather than inheriting an owner from the host.
            ForeignTarEntry(
                name: "maximum", content: "maximum", uid: 4_294_967_294, gid: 4_000_000_000,
                pax: [("uid", "4294967294"), ("gid", "4000000000")]),
        ])
        let response = try await putOwnedArchive(harness, name, into: "/tmp", archive: archive)
        #expect(response.status == 200, "\(describe(response))")
        #expect(try await guestOwner(harness, name, "/tmp/plain") == "33:44")
        #expect(try await guestOwner(harness, name, "/tmp/maximum") == "4294967294:4000000000")
        // A file carrying the maximum ID is still a readable regular file with
        // the uploaded content, checked as an unrelated non-root account.
        #expect(try await runDocker(harness, ["exec", "--user", "65534", name, "cat", "/tmp/maximum"]) == "maximum")
        _ = try await runDocker(harness, ["rm", "-f", name])
        #expect(harness.store.snapshot().containers.isEmpty)
    }
}

/// (b) A numeric `Config.User` replaces whatever the client archive declared.
@Test(.enabled(if: archiveOwnershipEnabled))
func nativeArchiveOwnershipOverridesIncomingIDsWithConfiguredNumericUser() async throws {
    try await withOwnershipHarness("fixed") { harness in
        let name = try await startOwnershipContainer(harness, tag: "fixed", user: "1001:1002")
        let response = try await putOwnedArchive(
            harness, name, into: "/tmp",
            archive: foreignTar([ForeignTarEntry(name: "fixed", content: "payload", uid: 123, gid: 456)]))
        #expect(response.status == 200, "\(describe(response))")
        #expect(try await guestOwner(harness, name, "/tmp/fixed") == "1001:1002")
        // The configured user is the container user, so these are real non-root
        // reads and writes against the imported file.
        #expect(try await runDocker(harness, ["exec", name, "cat", "/tmp/fixed"]) == "payload")
        _ = try await runDocker(harness, ["exec", name, "sh", "-c", "printf + >> /tmp/fixed"])
        #expect(try await guestContent(harness, name, "/tmp/fixed") == "payload+")
        #expect(
            try await dockerStatus(
                harness, ["exec", "--user", "65534", name, "sh", "-c", "printf x >> /tmp/fixed"]) != 0)
        #expect(try await guestContent(harness, name, "/tmp/fixed") == "payload+")
        _ = try await runDocker(harness, ["rm", "-f", name])
        #expect(harness.store.snapshot().containers.isEmpty)
    }
}

/// (c) A named `Config.User` resolves against the workload's own passwd, and the
/// expected identity is learned from the guest, not hardcoded here.
@Test(.enabled(if: archiveOwnershipEnabled))
func nativeArchiveOwnershipResolvesNamedUserFromWorkloadPasswd() async throws {
    try await withOwnershipHarness("named") { harness in
        let name = try await startOwnershipContainer(harness, tag: "named", user: "nobody")
        let expected = try await guestIDs(harness, name, account: "nobody")
        #expect(expected != "123:456")
        let response = try await putOwnedArchive(
            harness, name, into: "/tmp",
            archive: foreignTar([ForeignTarEntry(name: "named", content: "payload", uid: 123, gid: 456)]))
        #expect(response.status == 200, "\(describe(response))")
        #expect(try await guestOwner(harness, name, "/tmp/named") == expected)
        _ = try await runDocker(harness, ["rm", "-f", name])
        #expect(harness.store.snapshot().containers.isEmpty)
    }
}

/// (d) A stopped container must resolve the account from its own disk. The record
/// is changed first, so the helper image's untouched `nobody` cannot pass.
@Test(.enabled(if: archiveOwnershipEnabled))
func nativeArchiveOwnershipReadsStoppedTargetPasswdNotHelperImage() async throws {
    try await withOwnershipHarness("stopped") { harness in
        let name = try await startOwnershipContainer(harness, tag: "stopped", user: "nobody")
        // Rewrite the workload's own entry in place (same inode, explicit root exec).
        let rewrite = """
            awk -F: 'BEGIN { OFS = ":" } $1 == "nobody" { $3 = 12345; $4 = 12346 } { print }' \
            /etc/passwd > /tmp/dockair-passwd &&
            cat /tmp/dockair-passwd > /etc/passwd &&
            awk -F: 'BEGIN { OFS = ":" } $1 == "nobody" { $3 = 12346 } { print }' \
            /etc/group > /tmp/dockair-group &&
            cat /tmp/dockair-group > /etc/group
            """
        _ = try await runDocker(harness, ["exec", "--user", "0", name, "sh", "-c", rewrite])
        #expect(try await guestIDs(harness, name, account: "nobody") == "12345:12346")
        _ = try await runDocker(harness, ["stop", "--time", "1", name])
        try await waitForOwnershipState(harness, name, "stopped")
        let response = try await putOwnedArchive(
            harness, name, into: "/tmp",
            archive: foreignTar([ForeignTarEntry(name: "stopped", content: "payload", uid: 7, gid: 8)]))
        #expect(response.status == 200, "\(describe(response))")
        _ = try await runDocker(harness, ["start", name])
        try await waitForOwnershipState(harness, name, "running")
        #expect(try await guestOwner(harness, name, "/tmp/stopped") == "12345:12346")
        _ = try await runDocker(harness, ["rm", "-f", name])
        #expect(harness.store.snapshot().containers.isEmpty)
    }
}

/// (e) A child-only archive must leave an existing destination parent — owner and
/// mode — exactly as root left it, for both ownership plans.
@Test(.enabled(if: archiveOwnershipEnabled))
func nativeArchiveOwnershipLeavesExistingDestinationParentAlone() async throws {
    try await withOwnershipHarness("parent") { harness in
        for user in [nil, "nobody"] as [String?] {
            // Create each real native container with its actual configured user;
            // do not manufacture a mismatch between Store and native configuration.
            let name = try await startOwnershipContainer(harness, tag: "parent", user: user)
            let expected: String
            if let user {
                expected = try await guestIDs(harness, name, account: user)
            } else {
                expected = "77:88"
            }
            _ = try await runDocker(
                harness,
                [
                    "exec", "--user", "0", name, "sh", "-c",
                    "mkdir -p /tmp/kept && chown 4321:4322 /tmp/kept && chmod 0711 /tmp/kept",
                ])
            let response = try await putOwnedArchive(
                harness, name, into: "/tmp",
                archive: foreignTar([
                    ForeignTarEntry(name: "kept/child", content: "existing", uid: 77, gid: 88),
                    ForeignTarEntry(name: "missing/child", content: "new", uid: 77, gid: 88),
                ]))
            #expect(response.status == 200, "\(describe(response))")
            #expect(try await guestOwner(harness, name, "/tmp/kept") == "4321:4322")
            #expect(try await guestMode(harness, name, "/tmp/kept") == "711")
            #expect(try await guestOwner(harness, name, "/tmp/kept/child") == expected)
            #expect(try await guestOwner(harness, name, "/tmp/missing/child") == expected)
            #expect(try await guestOwner(harness, name, "/tmp/missing") == "0:0")
            _ = try await runDocker(harness, ["rm", "-f", name])
            #expect(harness.store.snapshot().containers.isEmpty)
        }
    }
}
