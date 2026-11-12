import Darwin
import Foundation
import Testing

@testable import DockAirCore

/// Isolates this test's private gateway reference. Actor methods can reenter
/// across awaits: lifecycle ordering comes from cleanup cancelling and awaiting
/// the control task before it stops this supervisor, not from actor isolation alone.
private actor GatewaySupervisor {
    private let store: Store
    private let runtime: NativeRuntime
    private let socket: String
    private var server: GatewayServer?
    private(set) var restarts = 0

    init(store: Store, runtime: NativeRuntime, socket: String) {
        self.store = store
        self.runtime = runtime
        self.socket = socket
    }

    func start() async throws {
        guard server == nil else { return }
        server = try await GatewayServer.start(gateway: Gateway(store: store, runtime: runtime), socket: socket)
    }

    /// Replace only this test's gateway server: a fresh `Gateway` over the same
    /// `Store` and the same socket. The guest VM, its containers and their
    /// records are untouched, which is what the verifier's recovery stage proves.
    func restart() async throws {
        if let current = server {
            server = nil
            await current.stop()
        }
        server = try await GatewayServer.start(gateway: Gateway(store: store, runtime: runtime), socket: socket)
        restarts += 1
    }

    func stop() async {
        guard let current = server else { return }
        server = nil
        await current.stop()
    }
}

/// Test-only recovery handshake used by `examples/compose-watch/verify.mjs`.
///
/// The verifier may only write a correlated identifier into its own private
/// fixture root. This type reads exactly that one fixed file name and answers
/// with exactly one other fixed file name. No command, callback, endpoint or
/// caller-chosen path can cross the boundary, and the identifier is a
/// correlation value only: it grants nothing and is invalid outside this run.
private struct GatewayControlHandshake {
    static let kind = "dockair-watch-control"
    static let action = "restart-gateway"
    static let requestName = "restart-request.json"
    static let responseName = "restart-response.json"
    static let maxBytes = 4096
    let root: String

    var requestPath: String { root + "/" + Self.requestName }
    var responsePath: String { root + "/" + Self.responseName }

    func removeFiles() {
        for path in [requestPath, responsePath] { try? FileManager.default.removeItem(atPath: path) }
    }

    /// The pending identifier, or nil when no request exists yet. A malformed
    /// request is refused rather than guessed at.
    func pendingIdentifier() throws -> String? {
        var info = stat()
        guard lstat(requestPath, &info) == 0 else { return nil }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw invalid("the fixture control request is not a regular file")
        }
        guard info.st_size > 0, info.st_size <= Int64(Self.maxBytes) else {
            throw invalid("the fixture control request is empty or too large")
        }
        let data: Data
        do { data = try Data(contentsOf: URL(fileURLWithPath: requestPath)) } catch {
            throw invalid("the fixture control request could not be read")
        }
        guard let parsed = try? JSONSerialization.jsonObject(with: data), let object = parsed as? [String: Any],
            object["kind"] as? String == Self.kind, object["action"] as? String == Self.action,
            let identifier = object["token"] as? String, identifier.count == 32,
            identifier.allSatisfy({ "0123456789abcdef".contains($0) })
        else { throw invalid("the fixture control request does not carry a valid restart identifier") }
        return identifier
    }

    /// Answer with the same identifier. The write is atomic, so the verifier
    /// never observes a partially written ack.
    func acknowledge(_ identifier: String, ready: Bool, restarts: Int) throws {
        let body: [String: Any] = [
            "kind": Self.kind, "action": Self.action, "token": identifier, "ready": ready, "restarts": restarts,
        ]
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        try (data + Data("\n".utf8)).write(to: URL(fileURLWithPath: responsePath), options: [.atomic])
    }
}

/// Answer at most one handshake request and then finish. The caller always
/// cancels and awaits this task, so no poll and no ack outlives the test.
private func startGatewayControlListener(
    handshake: GatewayControlHandshake, supervisor: GatewaySupervisor
) -> Task<Void, Never> {
    Task {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            let identifier: String?
            do { identifier = try handshake.pendingIdentifier() } catch { continue }
            guard let identifier else { continue }
            handshake.removeFiles()
            var ready = false
            var restarts = 0
            do {
                try await withTimeout(.seconds(60)) { try await supervisor.restart() }
                ready = true
                restarts = await supervisor.restarts
            } catch {
                ready = false
            }
            try? handshake.acknowledge(identifier, ready: ready, restarts: restarts)
            // A failed restart is reported once and never retried: the verifier
            // turns the ack into a static failure instead of waiting.
            return
        }
    }
}

/// A cached-image-only Compose Watch workflow against a private gateway.
/// This does not start the shared builder, pull images or collect image blobs.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_WATCH"] == "1"))
func nativeComposeWatch() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    let runtime = try await NativeRuntime()
    // Apple's CLI hides configured infra images even for an explicit inspect.
    // Check the SDK inventory, including those images, before and after the run.
    func imageIdentities() async throws -> [String] {
        try await runtime.images().map { try phase2ImageIdentity(image: $0) }.sorted()
    }
    let imagesBefore = try await imageIdentities()
    if let selectedInit = ProcessInfo.processInfo.environment["DOCKAIR_INIT_IMAGE"] {
        _ = try await runtime.image(selectedInit)
        print("native-compose-watch-init: \(selectedInit)")
    }
    // Fail on a cache miss instead of downloading a workload as a side effect.
    _ = try await runtime.image("python:3.12-alpine")
    let compose = try executablePath("docker-compose")
    let node = try executablePath("node")
    let store = try Store(directory: directory + "/state")
    let socket = directory + "/docker.sock"
    let supervisor = GatewaySupervisor(store: store, runtime: runtime, socket: socket)
    try await supervisor.start()
    let handshake = GatewayControlHandshake(root: directory)
    handshake.removeFiles()
    // The listener only reacts to a request the verifier writes after its own
    // checks have passed, so the restart happens while watch is alive.
    let control = startGatewayControlListener(handshake: handshake, supervisor: supervisor)
    func cleanup() async {
        control.cancel()
        await control.value
        await supervisor.stop()
        // Only a matching record in this fresh private store authorizes fallback
        // cleanup. Never select native resources by a broad name prefix.
        for record in store.snapshot().containers.values {
            if let native = try? await runtime.container(record.runtimeName),
                native["configuration"]["labels"]["io.dockair.id"].string == record.id
            {
                try? await runtime.delete(record.runtimeName, force: true)
            }
        }
        handshake.removeFiles()
    }
    do {
        var environment = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("COMPOSE_")
                && !$0.key.hasPrefix("BUILDX_") && !$0.key.hasPrefix("DOCKAIR_")
                && $0.key != "DEBUG"
        }
        environment["DOCKAIR_VERIFY_ROOT"] = directory
        environment["DOCKER_HOST"] = "unix://" + socket
        environment["DOCKER_CONFIG"] = directory + "/docker-config"
        environment["TMPDIR"] = directory + "/tmp"
        try privateDirectory(directory + "/tmp")
        try privateDirectory(directory + "/docker-config")
        try privateDirectory(directory + "/docker-config/cli-plugins")
        try FileManager.default.createSymbolicLink(
            atPath: directory + "/docker-config/cli-plugins/docker-compose", withDestinationPath: compose)
        // `restartSupported` is the native promise behind the recovery handshake:
        // the verifier may ask this fixture to replace its gateway, and it must
        // observe `compose-watch-recovery-ok` in the output as well.
        let fixture: JSON = [
            "kind": "compose-watch", "dataDir": .string(store.directory), "restartSupported": .bool(true),
        ]
        try fixture.data().write(to: URL(fileURLWithPath: directory + "/fixture.json"))
        let result = try await ProcessRunner(binary: node, environment: environment).run(
            [root + "/examples/compose-watch/verify.mjs"], timeout: .seconds(480))
        let output = String(decoding: result.stdout + result.stderr, as: UTF8.self)
        try #require(result.code == 0, "\(output)")
        try #require(output.contains("compose-watch-ok"), "the verifier must report a completed run")
        try #require(
            output.contains("compose-watch-recovery-ok"),
            "the native fixture must actually replace its private gateway while watch stays alive")
        print(output)
        let restarts = await supervisor.restarts
        #expect(restarts >= 1, "the private gateway must have been replaced through the handshake")
        #expect(store.snapshot().containers.isEmpty)
        #expect(store.snapshot().volumes.isEmpty)
        #expect(store.snapshot().networks.isEmpty)
        await cleanup()
        #expect(try await imageIdentities() == imagesBefore, "all SDK image references/digests must be preserved")
        print("native-compose-watch-images-preserved: \(imagesBefore.count) (including infrastructure)")
    } catch {
        await cleanup()
        #expect(try await imageIdentities() == imagesBefore, "failure cleanup must preserve all SDK image references")
        throw error
    }
}
