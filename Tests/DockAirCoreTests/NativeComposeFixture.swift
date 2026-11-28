import Darwin
import Foundation
import Testing

@testable import DockAirCore

// Shared native fixture for the Compose example verifiers
// (`examples/compose-watch/verify.mjs`, `examples/compose-stack/verify.mjs`).

/// Isolates one test's private gateway reference. Actor methods can reenter
/// across awaits: lifecycle ordering comes from cleanup cancelling and awaiting
/// the control task before it stops this supervisor, not from actor isolation alone.
actor GatewaySupervisor {
    private let store: Store
    private let runtime: NativeRuntime
    private let socket: String
    private let logCollector: String?
    private var server: GatewayServer?
    private(set) var restarts = 0

    init(store: Store, runtime: NativeRuntime, socket: String, logCollector: String?) {
        self.store = store
        self.runtime = runtime
        self.socket = socket
        self.logCollector = logCollector
    }

    func start() async throws {
        guard server == nil else { return }
        server = try await GatewayServer.start(
            gateway: Gateway(store: store, runtime: runtime, logCollector: logCollector), socket: socket)
    }

    /// Replace only this test's gateway server: a fresh `Gateway` over the same
    /// `Store` and the same socket. The guest VMs, their containers and their
    /// records are untouched, which is what the verifiers' recovery stages prove.
    func restart() async throws {
        if let current = server {
            server = nil
            await current.stop()
        }
        try await start()
        restarts += 1
    }

    func stop() async {
        guard let current = server else { return }
        server = nil
        await current.stop()
    }
}

/// Test-only recovery handshake used by the Compose example verifiers.
///
/// A verifier may only write a correlated identifier into its own private
/// fixture root. This type reads exactly that one fixed file name and answers
/// with exactly one other fixed file name. No command, callback, endpoint or
/// caller-chosen path can cross the boundary, and the identifier is a
/// correlation value only: it grants nothing and is invalid outside this run.
struct GatewayControlHandshake {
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
func startGatewayControlListener(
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

/// What a completed verifier run left behind for its test to check.
struct ComposeVerifierRun {
    let output: String
    let gatewayRestarts: Int
}

/// Run one cached-image-only Compose example verifier against a private
/// gateway that it may ask to replace once through the handshake above.
///
/// The fixture root holds the gateway socket, a fresh Store, a private Docker
/// configuration with Compose, a private TMPDIR and a `fixture.json` naming
/// `kind`. Every input image must already be cached. Build-enabled cases also
/// get buildx and must restore the existing managed builder. Only records in
/// the fresh Store authorize fallback deletion, and the complete native
/// inventory (container states, networks, native volumes and every image
/// reference/digest, including infrastructure images Apple's CLI hides) must
/// match the one taken before the run.
func runComposeVerifier(
    kind: String, script: String, label: String, images: [String], timeout: Duration, arguments: [String] = [],
    allowManagedBuild: Bool = false, logCollector: String? = nil
) async throws -> ComposeVerifierRun {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    let runtime = try await NativeRuntime()
    let inventoryBefore = try await capturePhase2Profile(runtime)
    let builder = inventoryBefore.containers["buildkit"]
    if allowManagedBuild {
        try #require(builder == "running" || builder == "stopped", "a managed buildkit worker must already exist")
    }
    if let selectedInit = ProcessInfo.processInfo.environment["DOCKAIR_INIT_IMAGE"] {
        _ = try await runtime.image(selectedInit)
        print("\(label)-init: \(selectedInit)")
    }
    // Fail on a cache miss instead of downloading a workload as a side effect.
    for image in images { _ = try await runtime.image(image) }
    let compose = try executablePath("docker-compose")
    let node = try executablePath("node")
    let store = try Store(directory: directory + "/state")
    let socket = directory + "/docker.sock"
    let supervisor = GatewaySupervisor(store: store, runtime: runtime, socket: socket, logCollector: logCollector)
    try await supervisor.start()
    let handshake = GatewayControlHandshake(root: directory)
    handshake.removeFiles()
    // The listener only reacts to a request the verifier writes after its own
    // checks have passed, so the restart happens while the workload is alive.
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
    func inventoryPreserved() async throws {
        if allowManagedBuild, builder == "stopped",
            try await runtime.container("buildkit")["status"]["state"].string == "running"
        {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
        #expect(
            try await capturePhase2Profile(runtime) == inventoryBefore,
            "native containers, networks, volumes and image references/digests must be preserved")
    }
    do {
        var environment = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("COMPOSE_")
                && !$0.key.hasPrefix("BUILDX_") && !$0.key.hasPrefix("BUILDKIT_") && !$0.key.hasPrefix("DOCKAIR_")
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
        if allowManagedBuild {
            environment["DOCKER_BUILDKIT"] = "1"
            try FileManager.default.createSymbolicLink(
                atPath: directory + "/docker-config/cli-plugins/docker-buildx",
                withDestinationPath: try executablePath("docker-buildx"))
        }
        // `restartSupported` is the native promise behind the recovery handshake:
        // the verifier may ask this fixture to replace its gateway.
        let fixture: JSON = [
            "kind": .string(kind), "dataDir": .string(store.directory), "restartSupported": .bool(true),
        ]
        try fixture.data().write(to: URL(fileURLWithPath: directory + "/fixture.json"))
        let result = try await ProcessRunner(binary: node, environment: environment).run(
            [root + "/" + script] + arguments, timeout: timeout)
        let output = String(decoding: result.stdout + result.stderr, as: UTF8.self)
        try #require(result.code == 0, "\(output)")
        print(output)
        let restarts = await supervisor.restarts
        #expect(store.snapshot().containers.isEmpty)
        #expect(store.snapshot().volumes.isEmpty)
        #expect(store.snapshot().networks.isEmpty)
        await cleanup()
        try await inventoryPreserved()
        print("\(label)-inventory-preserved: \(inventoryBefore.images.count) images (including infrastructure)")
        return ComposeVerifierRun(output: output, gatewayRestarts: restarts)
    } catch {
        await cleanup()
        try await inventoryPreserved()
        throw error
    }
}
