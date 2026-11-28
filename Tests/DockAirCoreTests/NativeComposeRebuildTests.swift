import Darwin
import Foundation
import Testing

@testable import DockAirCore

private let nativeComposeRebuildEnabled =
    ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
    && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILD"] == "1"
    && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_REBUILD"] == "1"

private let rebuildOwnerLabel = "com.dockair.tests.compose-rebuild.owner"

@Test func nativeFixtureOwnerLabelsPassCreateValidation() throws {
    let source = nativeOnBuildContainerName(newID())
    try checkName(source)
    try checkName(source + "-child")
    for label in [nativeOnBuildOwnerLabel, rebuildOwnerLabel] {
        try validateCreate(["Image": "alpine:3.22", "Labels": .object([label: "fixture"])])
    }
}

/// Shared by both native fixtures: a suspended or failed drain cannot authorize
/// cleanup. Cancellation also retains evidence rather than starting mutations.
func withNativeFixtureCleanupBarrier(
    stop: () async throws -> Void, cleanup: () async throws -> Void
) async throws {
    try await stop()
    try Task.checkCancellation()
    try await cleanup()
}

private actor NativeCleanupBarrierProbe {
    private(set) var events: [String] = []
    private var entered: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?

    func stop() async {
        events.append("stopping")
        entered?.resume()
        entered = nil
        await withCheckedContinuation { release = $0 }
        events.append("drained")
    }

    func waitUntilStopping() async {
        if events.isEmpty {
            await withCheckedContinuation { entered = $0 }
        }
    }

    func finishStopping() {
        release?.resume()
        release = nil
    }

    func cleanup() { events.append("cleanup") }
}

@Test func nativeFixtureCleanupWaitsForDrain() async throws {
    let probe = NativeCleanupBarrierProbe()
    let task = Task {
        try await withNativeFixtureCleanupBarrier(
            stop: { await probe.stop() }, cleanup: { await probe.cleanup() })
    }
    await probe.waitUntilStopping()
    #expect(await probe.events == ["stopping"])
    await probe.finishStopping()
    try await task.value
    #expect(await probe.events == ["stopping", "drained", "cleanup"])
}

@Test func nativeFixtureCleanupDoesNotFollowFailedDrain() async {
    let probe = NativeCleanupBarrierProbe()
    do {
        try await withNativeFixtureCleanupBarrier(
            stop: { throw CancellationError() }, cleanup: { await probe.cleanup() })
        Issue.record("failed drain incorrectly authorized cleanup")
    } catch {
        #expect(error is CancellationError)
    }
    #expect(await probe.events.isEmpty)
}

private struct RebuildOwnership: Decodable {
    let kind: String
    let owner: String
    let project: String
    let image: String
}

private func rebuildRequire(_ condition: Bool, _ message: String) throws {
    guard condition else { throw APIError(500, message) }
}

/// The verifier generates this receipt before building. Never infer ownership
/// from a prefix or accept an arbitrary image reference from a failed process.
private func rebuildOwnership(root: String) throws -> RebuildOwnership {
    let path = root + "/rebuild-owner.json"
    var info = stat()
    try rebuildRequire(
        lstat(path, &info) == 0
            && info.st_mode & S_IFMT == S_IFREG
            && info.st_uid == getuid()
            && info.st_mode & 0o7777 == 0o600
            && info.st_size > 0 && info.st_size <= 4096,
        "rebuild owner receipt must be an owner-private regular file of at most 4096 bytes")
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    var opened = stat()
    try rebuildRequire(
        fstat(fd, &opened) == 0
            && opened.st_dev == info.st_dev && opened.st_ino == info.st_ino
            && opened.st_mode == info.st_mode && opened.st_uid == info.st_uid
            && opened.st_size == info.st_size,
        "rebuild owner receipt changed before opening")
    // Never allocate or read more than the receipt limit, even if it grows.
    var data = Data(count: 4096)
    let count = data.withUnsafeMutableBytes { buffer in
        Darwin.read(fd, buffer.baseAddress!, buffer.count)
    }
    try rebuildRequire(
        count > 0 && count == Int(info.st_size)
            && fstat(fd, &opened) == 0 && opened.st_size == info.st_size
            && opened.st_mode == info.st_mode && opened.st_uid == info.st_uid,
        "rebuild owner receipt changed while reading")
    data = Data(data.prefix(count))
    let json = try JSONDecoder().decode(JSON.self, from: data)
    try rebuildRequire(
        Set(json.object.keys) == Set(["kind", "owner", "project", "image"]),
        "unexpected rebuild owner receipt fields")
    let receipt = try JSONDecoder().decode(RebuildOwnership.self, from: data)
    try rebuildRequire(
        receipt.kind == "compose-rebuild"
            && receipt.owner.utf8.count == 32
            && receipt.owner.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            && receipt.project == "dockairrb" + receipt.owner
            && receipt.image == "dockair-rebuild-" + receipt.owner + ":fixture",
        "invalid generated rebuild ownership receipt")
    return receipt
}

/// Persist bounded output tails as they arrive, including on verifier timeout.
private actor RebuildVerifierOutput {
    let root: String
    var stdout = Data()
    var stderr = Data()

    init(root: String) { self.root = root }

    func append(_ stream: UInt8, _ data: Data) throws {
        let limit = 64 * 1024
        if stream == 1 {
            stdout = Data((stdout.suffix(max(0, limit - data.count)) + data.suffix(limit)).suffix(limit))
            try stdout.write(to: URL(fileURLWithPath: root + "/verifier-stdout"))
        } else {
            stderr = Data((stderr.suffix(max(0, limit - data.count)) + data.suffix(limit)).suffix(limit))
            try stderr.write(to: URL(fileURLWithPath: root + "/verifier-stderr"))
        }
    }

    func combined() -> String { String(decoding: stdout + stderr, as: UTF8.self) }
}

private func rebuildTestReceiptData() -> Data {
    let owner = String(repeating: "a", count: 32)
    return Data(
        """
        {"kind":"compose-rebuild","owner":"\(owner)","project":"dockairrb\(owner)","image":"dockair-rebuild-\(owner):fixture"}
        """.utf8)
}

@Test
func rebuildOwnershipAcceptsPrivateReceipt() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let path = root + "/rebuild-owner.json"
    try rebuildTestReceiptData().write(to: URL(fileURLWithPath: path))
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    let receipt = try rebuildOwnership(root: root)
    try checkName(String(repeating: "a", count: 12) + "_" + receipt.project + "-cache-1")
    #expect(receipt.owner == String(repeating: "a", count: 32))
}

@Test(arguments: ["missing", "symlink", "directory", "public", "oversize", "empty"])
func rebuildOwnershipRejectsUnsafePaths(kind: String) throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let path = root + "/rebuild-owner.json"
    switch kind {
    case "missing": break
    case "directory": try privateDirectory(path)
    case "symlink":
        let target = root + "/target.json"
        try rebuildTestReceiptData().write(to: URL(fileURLWithPath: target))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
    default:
        let data =
            kind == "oversize"
            ? Data(repeating: 32, count: 4097)
            : kind == "empty" ? Data() : rebuildTestReceiptData()
        try data.write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes(
            [.posixPermissions: kind == "public" ? 0o644 : 0o600], ofItemAtPath: path)
    }
    #expect(throws: (any Error).self) { try rebuildOwnership(root: root) }
}

@Test(arguments: ["extra", "missing", "type", "owner", "project", "image", "kind", "array", "malformed"])
func rebuildOwnershipRejectsInvalidShapes(kind: String) throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let path = root + "/rebuild-owner.json"
    var object = try #require(
        JSONSerialization.jsonObject(with: rebuildTestReceiptData()) as? [String: Any])
    switch kind {
    case "extra": object["extra"] = "unexpected"
    case "missing": object.removeValue(forKey: "owner")
    case "type": object["owner"] = 42
    case "owner": object["owner"] = String(repeating: "A", count: 32)
    default: object[kind] = "not-generated"
    }
    let data: Data
    if kind == "array" {
        data = Data("[]".utf8)
    } else if kind == "malformed" {
        data = Data("{".utf8)
    } else {
        data = try JSONSerialization.data(withJSONObject: object)
    }
    try data.write(to: URL(fileURLWithPath: path))
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    #expect(throws: (any Error).self) { try rebuildOwnership(root: root) }
}

@Test
func rebuildVerifierOutputRetainsBoundedTails() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let capture = RebuildVerifierOutput(root: root)
    for stream in [UInt8(1), UInt8(2)] {
        try await capture.append(stream, Data(repeating: 65, count: 100_000))
        try await capture.append(stream, Data("tail".utf8))
    }
    let combined = await capture.combined()
    #expect(combined.utf8.count == 2 * 64 * 1024)
    for name in ["verifier-stdout", "verifier-stderr"] {
        let data = try Data(contentsOf: URL(fileURLWithPath: root + "/" + name))
        #expect(data.count == 64 * 1024)
        #expect(data.suffix(4) == Data("tail".utf8))
    }
}

/// Borrows only the already-running builder. No native service lifecycle or GC.
@Test(.enabled(if: nativeComposeRebuildEnabled))
func nativeComposeRebuild() async throws {
    try await runComposeRebuildFixture(dockairLabels: false)
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILD"] == "1"
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_LABELS"] == "1"))
func nativeDockAirComposeResourceLabels() async throws {
    try await runComposeRebuildFixture(dockairLabels: true)
}

private func runComposeRebuildFixture(dockairLabels: Bool) async throws {
    let runtime = try await NativeRuntime()
    try await checkBuildKit(runtime)
    let requiredImages: Set<String> = [
        "python:3.12-alpine", "postgres:17.6-alpine", "redis:7.4.5-alpine", serviceDNSImage,
    ]
    for image in try await runtime.infrastructureImages().union(requiredImages) {
        _ = try await runtime.image(image)
    }
    let bun = try executablePath("bun")
    _ = try executablePath("docker")
    let compose = try executablePath("docker-compose")
    let buildx = try executablePath("docker-buildx")
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().path
    let fixtureDirectory = repository + "/examples/compose-rebuild/"
    let script: [String]
    let success: String
    if dockairLabels {
        let binary = ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? repository + "/bin/dockair"
        _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
        script = [fixtureDirectory + "verify-labels.ts", binary]
        success = "compose-resource-labels-ok"
    } else {
        script = [fixtureDirectory + "verify.ts"]
        success = "compose-rebuild-ok"
    }
    // Exact SDK inventory, including infrastructure images, before any mutation.
    let baseline = try await capturePhase2Profile(runtime)
    let root = URL(fileURLWithPath: try temporaryDirectory()).resolvingSymlinksInPath().path
    try privateDirectory(root)
    var server: GatewayServer?
    var store: Store?
    var originalFailure: String?
    var cleanupFailures: [String] = []
    do {
        try JSONEncoder().encode(baseline).write(to: URL(fileURLWithPath: root + "/baseline.json"))
        let privateStore = try Store(directory: root + "/state")
        store = privateStore
        let privateServer = try await GatewayServer.start(
            gateway: Gateway(store: privateStore, runtime: runtime), socket: root + "/docker.sock")
        server = privateServer
        let config = root + "/docker-config"
        try privateDirectory(config)
        try privateDirectory(config + "/cli-plugins")
        try privateDirectory(root + "/tmp")
        for (name, binary) in [("docker-compose", compose), ("docker-buildx", buildx)] {
            try FileManager.default.createSymbolicLink(
                atPath: config + "/cli-plugins/" + name, withDestinationPath: binary)
        }
        try Data("{}".utf8).write(to: URL(fileURLWithPath: config + "/config.json"))
        var environment = ProcessInfo.processInfo.environment.filter { entry in
            !["DOCKER", "COMPOSE", "BUILDX", "DOCKAIR", "BUILDKIT"].contains {
                entry.key == $0 || entry.key.hasPrefix($0 + "_")
            } && entry.key != "DEBUG"
        }
        environment["DOCKAIR_VERIFY_ROOT"] = root
        environment["DOCKER_HOST"] = "unix://" + root + "/docker.sock"
        environment["DOCKER_CONFIG"] = config
        environment["TMPDIR"] = root + "/tmp"
        environment["DOCKER_BUILDKIT"] = "1"
        environment["BUILDX_BUILDER"] = "default"
        let fixture: JSON = ["kind": "compose-rebuild", "dataDir": .string(root + "/state")]
        let fixturePath = root + "/fixture.json"
        try fixture.data().write(to: URL(fileURLWithPath: fixturePath))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixturePath)
        let capture = RebuildVerifierOutput(root: root)
        let code = try await ProcessRunner(binary: bun, environment: environment).stream(script, timeout: .seconds(420))
        { stream, data in
            try await capture.append(stream, data)
        }
        let output = await capture.combined()
        try rebuildRequire(code == 0, "Compose rebuild verifier failed (\(code)): \(output)")
        try rebuildRequire(output.contains(success), "missing \(success): \(output)")
        print(output)
    } catch {
        originalFailure = String(describing: error)
    }

    // No cleanup may race an outstanding verifier/Buildx request. Await the
    // private server's full connection/stream drain; never time out this barrier.
    try await withNativeFixtureCleanupBarrier(
        stop: {
            if let server { await server.stop() }
        },
        cleanup: {
            // Validate the receipt even after verifier failure. A missing/invalid receipt
            // never authorizes native deletion or untagging.
            var ownership: RebuildOwnership?
            var imageReference: String?
            do {
                let receipt = try rebuildOwnership(root: root)
                let reference = try runtime.normalizeImageReference(receipt.image)
                try rebuildRequire(
                    !baseline.images.contains { $0.hasPrefix(reference + "|") },
                    "rebuild image reference was present in the baseline")
                ownership = receipt
                imageReference = reference
            } catch { cleanupFailures.append("ownership validation: \(error)") }

            if let store, let ownership {
                for record in store.snapshot().containers.values {
                    do {
                        try rebuildRequire(
                            record.config["Labels"][rebuildOwnerLabel].string == ownership.owner,
                            "private container does not carry the exact rebuild owner")
                        // Native fallback is authorized by BOTH private-store ownership
                        // and native labels, not merely a matching runtime ID.
                        let natives = try await runtime.containers()
                        if let native = natives.first(where: { $0["configuration"]["id"].string == record.runtimeName })
                        {
                            try rebuildRequire(
                                !baseline.containers.keys.contains(record.runtimeName)
                                    && native["configuration"]["labels"]["io.dockair.id"].string == record.id
                                    && native["configuration"]["labels"][rebuildOwnerLabel].string == ownership.owner,
                                "refusing fallback cleanup without exact native rebuild ownership")
                            try await runtime.delete(record.runtimeName, force: true)
                        }
                    } catch { cleanupFailures.append("container cleanup: \(error)") }
                }
            }
            if let reference = imageReference, let ownership {
                do {
                    let images = try await runtime.images()
                    if images.contains(where: { $0["buildReference"].string == reference }) {
                        let image = try await runtime.image(reference)
                        let variants = image["variants"].array.filter { !isComposeBuildAttestation($0) }
                        try rebuildRequire(
                            !variants.isEmpty
                                && variants.allSatisfy {
                                    $0["config"]["config"]["Labels"][rebuildOwnerLabel].string == ownership.owner
                                }, "refusing to untag rebuild image without exact owner label")
                        // Exact normalized store key; untagImage explicitly disables GC.
                        try await runtime.untagImage(reference)
                    }
                } catch { cleanupFailures.append("image cleanup: \(error)") }
            }
        })
    if let store {
        let state = store.snapshot()
        if !state.containers.isEmpty || !state.networks.isEmpty || !state.volumes.isEmpty {
            cleanupFailures.append(
                "private store still contains containers, networks or volumes; retaining evidence (no broad cleanup)")
        }
    }
    do {
        let after = try await capturePhase2Profile(runtime)
        try JSONEncoder().encode(after).write(to: URL(fileURLWithPath: root + "/after.json"))
        try rebuildRequire(after == baseline, "native SDK inventory differs from baseline after rebuild cleanup")
        print(
            "compose-rebuild-inventory-preserved: \(after.containers.count) containers, \(after.networks.count) networks, \(after.volumes.count) volumes, \(after.images.count) images"
        )
    } catch { cleanupFailures.append("inventory verification: \(error)") }
    if originalFailure == nil && cleanupFailures.isEmpty {
        do { try FileManager.default.removeItem(atPath: root) } catch {
            cleanupFailures.append("private root cleanup: \(error)")
        }
    }
    if originalFailure != nil || !cleanupFailures.isEmpty {
        var failures = originalFailure.map { ["original: " + $0] } ?? []
        failures += cleanupFailures
        do {
            try Data(failures.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: root + "/failure.txt"))
        } catch { failures.append("failure evidence write: \(error)") }
        throw APIError(500, failures.joined(separator: "\n") + "\nEvidence retained: " + root)
    }
}
