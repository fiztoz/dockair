import Foundation
import Synchronization
import Testing

@testable import DockAirCore

/// Fixed marker served by the published Python workload, and the single static
/// record the CoreDNS document answers, copied from the service DNS tests.
private let reproMarker = "dockair-native-net-repro-ok"
private let reproProbeName = "probe"
private let reproProbeAddress = "10.20.30.40"
private let reproCorefile = ". {\n hosts /dev/null {\n  10.20.30.40 probe\n  ttl 1\n }\n}\n"

/// One bounded host-side HTTP attempt at the published loopback port.
private struct ReproHostProbe {
    let code: Int32
    let body: String
    let error: String
}

/// The application's identity, captured once it is HTTP-ready. Every later
/// stage must leave these values alone, so a replaced or restarted VM fails at
/// the stage that caused it.
private struct ReproAppIdentity: Sendable {
    let id: String
    let runtimeName: String
    let runID: String
    let observedStart: String
    let state: String
}

/// Native inventory before the first VM, compared again after cleanup. A
/// difference is reported, never repaired: this test only deletes resources it
/// created and owns.
private struct ReproBaseline: Equatable, Codable {
    let containers: [String: String]
    let networks: [String]
    let images: [String]
}

private func reproStage(_ mode: String, _ stage: String, _ detail: String = "") {
    FileHandle.standardError.write(
        Data("native-network-repro \(Date().ISO8601Format()) \(mode) \(stage) \(detail)\n".utf8))
}

/// Keep captured text printable and short: failure evidence carries no guest
/// environment, image configuration or arbitrary file contents.
private func reproText(_ data: Data, limit: Int = 256) -> String {
    let characters = String(decoding: data.prefix(limit), as: UTF8.self).map { character -> Character in
        guard let value = character.asciiValue, value == 9 || (32...126).contains(value) else { return "?" }
        return character
    }
    return String(characters).trimmingCharacters(in: .whitespacesAndNewlines)
}

private func reproCall(
    _ docker: ProcessRunner, _ arguments: [String], timeout: Duration = .seconds(180)
) async throws -> String {
    let result = try await docker.run(arguments, timeout: timeout)
    guard result.code == 0 else {
        throw APIError(
            500,
            "docker \(arguments.joined(separator: " ")) exited \(result.code): "
                + reproText(result.stdout + result.stderr, limit: 512))
    }
    return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

private func reproProbe(_ curl: ProcessRunner, port: UInt16) async -> ReproHostProbe {
    do {
        let result = try await curl.run(
            [
                "--noproxy", "*", "--silent", "--show-error", "--fail", "--max-time", "2",
                "http://127.0.0.1:\(port)/",
            ], timeout: .seconds(8))
        return ReproHostProbe(
            code: result.code, body: String(decoding: result.stdout, as: UTF8.self),
            error: reproText(result.stderr))
    } catch is DeadlineExceeded {
        return ReproHostProbe(code: -1, body: "", error: "curl exceeded its 8 s deadline")
    } catch {
        return ReproHostProbe(code: -1, body: "", error: "curl could not run")
    }
}

/// Bounded startup wait on a 15 s wall-clock deadline. Exhaustion is a startup
/// failure, which is the only case allowed to report an unreachable host before
/// the first readiness.
private func reproAwaitReady(
    _ curl: ProcessRunner, port: UInt16, mode: String, stage: String, deadline: Duration = .seconds(15)
) async throws -> ReproHostProbe {
    let limit = ContinuousClock.now + deadline
    var attempt = 0
    var last = ReproHostProbe(code: -1, body: "", error: "no attempt")
    while ContinuousClock.now < limit {
        attempt += 1
        last = await reproProbe(curl, port: port)
        if last.code == 0, last.body == reproMarker {
            reproStage(mode, stage, "attempt \(attempt)")
            return last
        }
        try await Task.sleep(for: .milliseconds(250))
    }
    throw APIError(
        500,
        "the application never answered on 127.0.0.1:\(port) within \(deadline) "
            + "(\(attempt) attempts): curl exit \(last.code), \(last.error)")
}

/// Cancellable one-shot latch. `AsyncStream` cooperates with task cancellation,
/// and the opening child always finishes the continuation in a `defer`, so a
/// failure before the sequencing step cannot leave the waiter parked.
private func reproAwaitGate(_ gate: AsyncStream<Void>) async throws {
    for await _ in gate { return }
    try Task.checkCancellation()
    throw APIError(500, "the sequencing latch closed before the next stage could start")
}

/// `nslookup` exit status plus whether the fixed record came back. Only these
/// two facts are kept: no guest resolver output is echoed.
private func reproLookup(
    _ container: ProcessRunner, _ client: String, attempts: Int = 1
) async -> (code: Int32, answered: Bool) {
    var last: (code: Int32, answered: Bool) = (-1, false)
    for attempt in 1...attempts {
        guard
            let result = try? await container.run(
                ["exec", client, "nslookup", reproProbeName], timeout: .seconds(15))
        else {
            return (-1, false)
        }
        last = (result.code, String(decoding: result.stdout, as: UTF8.self).contains(reproProbeAddress))
        if last.code == 0, last.answered { return last }
        if attempt < attempts { try? await Task.sleep(for: .milliseconds(250)) }
    }
    return last
}

private func reproResolverAddress(_ runtime: NativeRuntime, _ name: String) async throws -> String {
    let native = try await runtime.container(name)
    let address = native["status"]["networks"].array.first?["ipv4Address"].string ?? ""
    guard !address.isEmpty else { throw APIError(500, "the resolver has no IPv4 status") }
    return String(address.split(separator: "/", maxSplits: 1)[0])
}

/// Exactly one attachment, with the address and MAC the SDK reports. Missing
/// metadata fails instead of collapsing into an empty string.
private func reproAttachment(
    _ runtime: NativeRuntime, _ name: String
) async throws -> (network: String, address: String, mac: String) {
    let native = try await runtime.container(name)
    let networks = native["status"]["networks"].array
    guard networks.count == 1 else {
        throw APIError(500, "container \(name) does not have exactly one network attachment")
    }
    let network = networks[0]["network"].string
    let address = networks[0]["ipv4Address"].string
    let mac = networks[0]["macAddress"].string
    guard !network.isEmpty, !address.isEmpty, !mac.isEmpty else {
        throw APIError(500, "container \(name) attachment has no network, IPv4 or MAC metadata")
    }
    return (network, address, mac)
}

/// Fail-closed single-resource lookup: `nil` only when the SDK answered 404.
/// Anything else, including an XPC failure, is thrown so a delete decision can
/// never mistake an unreadable inventory for absence.
private func reproNative(_ runtime: NativeRuntime, _ name: String) async throws -> JSON? {
    do {
        return try await runtime.container(name)
    } catch {
        let mapped = runtimeError(error)
        if mapped.status == 404 { return nil }
        throw APIError(500, "native lookup of \(name) failed: \(mapped.message)")
    }
}

private func reproSubnet(_ runtime: NativeRuntime, _ network: String) async throws -> String {
    guard let owner = try await runtime.networks().first(where: { $0["id"].string == network }) else {
        throw APIError(500, "network \(network) is missing from the native inventory")
    }
    let subnet =
        owner["status"]["ipv4Subnet"].string.isEmpty
        ? owner["configuration"]["ipv4Subnet"].string : owner["status"]["ipv4Subnet"].string
    guard !subnet.isEmpty else { throw APIError(500, "network \(network) has no IPv4 subnet") }
    return subnet
}

/// Store key plus descriptor digest: two entries that only share a display name
/// must stay two identities.
private func reproImageIdentity(_ image: JSON) throws -> String {
    let reference = image["buildReference"].string
    guard !reference.isEmpty else {
        throw APIError(500, "native image inventory entry has no buildReference (store key)")
    }
    let digest = image["configuration"]["descriptor"]["digest"].string
    guard !digest.isEmpty else { throw APIError(500, "native image inventory entry has no descriptor digest") }
    return reference + "|" + digest
}

private func reproBaseline(_ runtime: NativeRuntime) async throws -> ReproBaseline {
    var containers: [String: String] = [:]
    for container in try await runtime.containers() {
        let id = container["configuration"]["id"].string
        let state = container["status"]["state"].string
        guard !id.isEmpty, !state.isEmpty else {
            throw APIError(500, "native container inventory returned an incomplete entry")
        }
        containers[id] = state
    }
    var networks: [String] = []
    for network in try await runtime.networks() {
        let id = network["id"].string
        guard !id.isEmpty else { throw APIError(500, "native network inventory returned an incomplete entry") }
        networks.append(id)
    }
    let images = try await runtime.images().map(reproImageIdentity)
    return ReproBaseline(containers: containers, networks: networks.sorted(), images: images.sorted())
}

private func reproAppIdentity(_ store: Store, _ runtime: NativeRuntime, _ app: String) async throws
    -> ReproAppIdentity
{
    let record = try store.container(app)
    let native = try await runtime.container(record.runtimeName)
    guard let runID = record.runID, let observedStart = record.observedStart else {
        throw APIError(500, "the application has no recorded start identity")
    }
    return ReproAppIdentity(
        id: record.id, runtimeName: record.runtimeName, runID: runID, observedStart: observedStart,
        state: native["status"]["state"].string)
}

/// Gated discriminator for concurrent native VM startup.
///
/// Goal: one published Python HTTP application on the default bridge stays
/// reachable while an unrelated project's network, CoreDNS resolver and
/// non-root client are created, started, restarted and torn down through a
/// direct `NativeRuntime`. The previous failing pair started both sides at once,
/// so concurrent VM startup and the client count were confounded; the mode
/// separates them:
///
/// - `serial`: the application is HTTP-ready before the peer starts at all.
/// - `overlap` (default): the application VM start is held until the resolver is
///   running, then happens while the peer client is created and started.
///
/// Both modes assert the same data plane: first lookup, resolver stop/restart,
/// resolver file update, second lookup, plus continuous host HTTP polling from
/// the first readiness until the DNS phase ends. The mode changes diagnostics,
/// never the expectation. Native assertions fail on any DNS or HTTP loss.
///
/// Images are resolved through the SDK before the first VM, so a cache miss
/// fails the preflight instead of pulling, building, tagging or pruning. Store,
/// socket, Docker config, temp folder and every resource name belong to this
/// test; nothing shared is started. A `owned-peers.json` ledger is written
/// before the first VM, so a retained directory always names every resource the
/// run could have created. Peer resources are removed while the application is
/// still running, with a required host probe around each delete, and the final
/// cleanup reuses the same idempotent helpers before removing this test's own
/// application record. Every SDK lookup treats only a 404 as absence and any
/// other failure as a refusal, so an unreadable inventory never authorises a
/// delete.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_NETWORK_REPRO"] == "1"))
func nativeConcurrentNetworkStartupIsolation() async throws {
    let mode = ProcessInfo.processInfo.environment["DOCKAIR_TEST_NETWORK_REPRO_MODE"] ?? "overlap"
    guard mode == "serial" || mode == "overlap" else {
        throw APIError(500, "DOCKAIR_TEST_NETWORK_REPRO_MODE must be serial or overlap")
    }
    let directory = try temporaryDirectory()
    var retainDirectory = false
    defer {
        if retainDirectory {
            print("native-network-repro: cleanup incomplete; retained " + directory)
        } else {
            try? FileManager.default.removeItem(atPath: directory)
        }
    }
    let runtime = try await NativeRuntime()
    // Cached references only, resolved through the SDK image API before the
    // first VM is created.
    guard let selectedInit = ProcessInfo.processInfo.environment["DOCKAIR_INIT_IMAGE"], !selectedInit.isEmpty else {
        throw APIError(500, "select DOCKAIR_INIT_IMAGE explicitly so the effective guest init is cache-checked")
    }
    let references = ["python:3.12-alpine", "alpine:3.22", serviceDNSImage, selectedInit]
    for reference in references { _ = try await runtime.image(reference) }
    // A second runtime instance owns the peer side, so the concurrent DNS
    // lifecycle never shares an adapter with the gateway control.
    let peerRuntime = try await NativeRuntime()
    let baseline = try await reproBaseline(runtime)
    if mode == "overlap" {
        try #require(
            baseline.containers.values.allSatisfy { $0 == "stopped" || $0 == "exited" },
            "Run on an idle runtime without a default anchor: a live attachment can mask bridge reuse.")
    }
    let baselinePath = directory + "/native-baseline.json"
    try JSONEncoder().encode(baseline).write(to: URL(fileURLWithPath: baselinePath), options: .withoutOverwriting)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: baselinePath)
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["TMPDIR"] = directory + "/tmp"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    try privateDirectory(environment["TMPDIR"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let curl = ProcessRunner(binary: try executablePath("curl"))
    // The peer side is driven through the native CLI, exactly as the service DNS
    // tests drive `exec`, so no gateway record is involved.
    let container = ProcessRunner(binary: try executablePath("container"))
    let image = "python:3.12-alpine"
    let suffix = String(newID().prefix(10))
    let app = "dockair-net-repro-app-" + suffix
    let network = "dockair-net-repro-net-" + suffix
    let resolverName = network + "-resolver"
    let clientName = network + "-client"
    let networkID = newID()
    let dnsDirectory = directory + "/dns-config"
    try privateDirectory(dnsDirectory)
    let resolvPath = dnsDirectory + "/resolv.conf"
    let resolver = ContainerRecord(
        id: newID(), name: resolverName, runtimeName: resolverName, created: nowString(),
        config: [
            "Image": .string(serviceDNSImage), "Entrypoint": ["/coredns"], "Cmd": ["-conf", "/config/Corefile"],
            "User": "0", "HostConfig": ["Memory": 268_435_456, "NanoCpus": 1_000_000_000],
        ], platform: "linux/arm64",
        mounts: [
            ResolvedMount(
                type: "bind", name: "", source: dnsDirectory, destination: "/config", rw: false, anonymous: false)
        ])
    // Non-root, read-only client with its own resolved.conf, as in the service
    // DNS tests. The file is written before creation and updated in place after
    // the resolver moves.
    var clientRecord = ContainerRecord(
        id: newID(), name: clientName, runtimeName: clientName, created: nowString(),
        config: [
            "Image": "alpine:3.22", "Entrypoint": ["sleep"], "Cmd": ["300"], "User": "65534:65534",
            "HostConfig": ["Memory": 268_435_456, "NanoCpus": 1_000_000_000, "ReadonlyRootfs": true],
        ], platform: "linux/arm64", mounts: [])
    clientRecord.serviceDNSPath = resolvPath
    let client = clientRecord
    let (gate, gateContinuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let appReady = Mutex(false)
    let peerReady = Mutex(false)
    let stopMonitor = Mutex(false)
    let identity = Mutex<ReproAppIdentity?>(nil)
    let lastHostAttempt = Mutex<ReproHostProbe?>(nil)
    let dnsCodes = Mutex<[String: Int32]>([:])
    var lastHost: ReproHostProbe? { lastHostAttempt.withLock { $0 } }

    /// The host port DockAir allocated for the application's fixed guest port.
    func publishedHostPort() -> UInt16? {
        let bindings = (try? store.container(app))?.config["HostConfig"]["PortBindings"] ?? .null
        return UInt16(bindings["8080/tcp"].array.first?["HostPort"].string ?? "")
    }

    /// Typed, test-owned evidence: the application's own loopback and link
    /// state, simple DNS status codes, and SDK metadata for the three peers.
    /// Nothing here is read from the guest environment or an image config.
    func diagnostics(_ stage: String) async -> JSON {
        var result: JSON = ["stage": .string(stage), "mode": .string(mode)]
        if let record = try? store.container(app) {
            result["appRecord"] = .string(record.id)
            result["appState"] = (try? await runtime.container(record.runtimeName))?["status"]["state"] ?? .null
        }
        result["hostPort"] = publishedHostPort().map { .integer(Int64($0)) } ?? .null
        if let lastHost {
            result["hostCurlExit"] = .integer(Int64(lastHost.code))
            result["hostCurlError"] = .string(lastHost.error)
        }
        result["hostReady"] = .bool(appReady.withLock { $0 })
        var peers: [JSON] = []
        for (role, name) in [("app", app), ("resolver", resolverName), ("client", clientName)] {
            // The application is read through the gateway's runtime, the peer
            // through its own instance.
            let adapter = role == "app" ? runtime : peerRuntime
            guard let native = try? await adapter.container(name) else { continue }
            let attachments = native["status"]["networks"].array.map { attachment in
                JSON.object([
                    "network": attachment["network"], "ipv4Address": attachment["ipv4Address"],
                    "macAddress": attachment["macAddress"],
                ])
            }
            peers.append(
                .object([
                    "role": .string(role), "id": native["configuration"]["id"],
                    "state": native["status"]["state"], "attachments": .array(attachments),
                ]))
        }
        result["sdkPeers"] = .array(peers)
        if peerReady.withLock({ $0 }),
            let routes = try? await container.run(
                [
                    "exec", clientName, "sh", "-c",
                    "ip -4 -o addr show dev eth0; ip route; ip neigh; cat /sys/class/net/eth0/carrier",
                ],
                timeout: .seconds(5))
        {
            result["clientNetwork"] = .string(reproText(routes.stdout, limit: 1024))
        }
        if let log = try? await peerRuntime.logs(resolverName) {
            defer { try? log.close() }
            if let data = try? log.read(upToCount: 4096) {
                let text = String(decoding: data, as: UTF8.self)
                result["resolverAnnouncedListen"] = .bool(text.contains(".:53"))
                result["resolverAnnouncedVersion"] = .bool(text.contains("CoreDNS-1.14.7"))
            }
        }
        if let owner = try? await peerRuntime.networks().first(where: { $0["id"].string == network }) {
            let status = owner["status"]["ipv4Subnet"].string
            result["networkSubnet"] = .string(status.isEmpty ? owner["configuration"]["ipv4Subnet"].string : status)
            result["networkLabel"] = owner["configuration"]["labels"]["io.dockair.id"]
        }
        result["dnsExitCodes"] = .object(
            dnsCodes.withLock { codes in
                codes.reduce(into: [String: JSON]()) { $0[$1.key] = .integer(Int64($1.value)) }
            })
        if let loopback = try? await docker.run(
            [
                "exec", app, "python3", "-c",
                "import urllib.request;print(urllib.request.urlopen('http://127.0.0.1:8080/',timeout=2).read().decode())",
            ], timeout: .seconds(10))
        {
            result["guestLoopbackExit"] = .integer(Int64(loopback.code))
            result["guestLoopback"] = .string(reproText(loopback.stdout + loopback.stderr))
        }
        if let link = try? await docker.run(
            ["exec", app, "sh", "-c", "cat /sys/class/net/eth0/operstate; ip -o -4 addr show dev eth0"],
            timeout: .seconds(10))
        {
            result["guestLink"] = .string(reproText(link.stdout + link.stderr))
        }
        return result
    }

    func report(_ stage: String) async {
        if let data = try? await diagnostics(stage).data() {
            FileHandle.standardError.write(data + Data("\n".utf8))
        }
    }

    /// Shared, idempotent peer-container teardown used mid-run and in final
    /// cleanup. A container is removed only when its exact recorded name carries
    /// this test's exact `io.dockair.id` label; absence is only a real 404, so an
    /// unreadable SDK is a refusal, not an empty listing.
    func removePeerContainer(_ record: ContainerRecord) async -> Bool {
        do {
            guard let native = try await reproNative(peerRuntime, record.runtimeName) else { return true }
            guard native["configuration"]["labels"]["io.dockair.id"].string == record.id else {
                retainDirectory = true
                Issue.record("native \(record.name) is not owned by this test; refusing to delete it")
                return false
            }
            try await peerRuntime.delete(record.runtimeName, force: true)
            return true
        } catch {
            retainDirectory = true
            let message =
                "owned native container \(record.name) could not be removed: "
                + reproText(Data(String(describing: error).utf8))
            Issue.record(Comment(rawValue: message))
            return false
        }
    }

    /// Shared, idempotent network teardown. Deletion needs this test's exact
    /// network ID label and a successfully read, attachment-free inventory; a
    /// failed inventory read refuses instead of assuming no attachments.
    func removePeerNetwork() async -> Bool {
        guard network != "default" else {
            retainDirectory = true
            Issue.record("refusing to delete the default network")
            return false
        }
        do {
            guard let native = try await peerRuntime.networks().first(where: { $0["id"].string == network })
            else { return true }
            guard native["configuration"]["labels"]["io.dockair.id"].string == networkID else {
                retainDirectory = true
                Issue.record("native network is not owned by this test; refusing to delete it")
                return false
            }
            let attached = try await peerRuntime.containers().contains { entry in
                let names = entry["status"]["networks"].array + entry["configuration"]["networks"].array
                return names.contains { $0["network"].string == network }
            }
            guard !attached else {
                retainDirectory = true
                Issue.record("owned network still has native attachments; refusing to delete it")
                return false
            }
            try await peerRuntime.deleteNetwork(network)
            return true
        } catch {
            retainDirectory = true
            let message =
                "owned network could not be removed: "
                + reproText(Data(String(describing: error).utf8))
            Issue.record(Comment(rawValue: message))
            return false
        }
    }

    /// Idempotent ownership-checked teardown. Peers first through the shared
    /// helpers, then only the records this test's private store names.
    func cleanup() async {
        await server.stop()
        _ = await removePeerContainer(client)
        _ = await removePeerContainer(resolver)
        _ = await removePeerNetwork()
        for record in store.snapshot().containers.values {
            do {
                _ = try await gateway.deleteContainer(
                    Request(method: "DELETE", uri: "/containers/\(record.id)?force=true"), ref: record.id)
            } catch {
                retainDirectory = true
                Issue.record("owned container cleanup refused; retaining its private store")
            }
        }
    }

    /// Peer-teardown probes are requirements, not diagnostics: a miss fails the
    /// stage and attaches typed guest control instead of waiving the check.
    func requireHostHTTP(_ stage: String, port: UInt16) async throws {
        let probe = await reproProbe(curl, port: port)
        lastHostAttempt.withLock { $0 = probe }
        guard probe.code == 0, probe.body == reproMarker else {
            let guest = await guestControl()
            await report(stage)
            throw APIError(
                500,
                "published loopback HTTP on 127.0.0.1:\(port) was lost at \(stage): "
                    + "curl exit \(probe.code), \(probe.error); guest \(guest)")
        }
    }

    /// Typed guest control used as evidence: exit status and link state only.
    func guestControl() async -> String {
        var evidence: [String] = []
        if let loopback = try? await docker.run(
            [
                "exec", app, "python3", "-c",
                "import urllib.request;print(urllib.request.urlopen('http://127.0.0.1:8080/',timeout=2).read().decode())",
            ], timeout: .seconds(10))
        {
            evidence.append("loopback exit \(loopback.code)")
        } else {
            evidence.append("loopback control unavailable")
        }
        if let link = try? await docker.run(
            ["exec", app, "sh", "-c", "cat /sys/class/net/eth0/operstate"], timeout: .seconds(10))
        {
            evidence.append("eth0 \(reproText(link.stdout, limit: 16))")
        }
        return evidence.joined(separator: ", ")
    }

    var failure: (any Error)?
    do {
        // Direct resource ledger, written before the first VM exists. If cleanup
        // later refuses, the retained directory still names what this test owns.
        let ledger: JSON = [
            "app": .object(["name": .string(app)]),
            "network": .object(["name": .string(network), "id": .string(networkID)]),
            "resolver": .object(["name": .string(resolverName), "id": .string(resolver.id)]),
            "client": .object(["name": .string(clientName), "id": .string(client.id)]),
        ]
        try ledger.data().write(to: URL(fileURLWithPath: directory + "/owned-peers.json"), options: .atomic)
        // The application keeps the Docker default bridge and publishes only a
        // loopback port. Its whole HTTP workload lives in the guest's own /tmp.
        _ = try await reproCall(
            docker,
            [
                "create", "--pull=never", "--name", app, "--memory", "256m", "--cpus", "1", "-p", "127.0.0.1::8080",
                image, "sh", "-c",
                "mkdir -p /tmp/www; printf \(reproMarker) > /tmp/www/index.html; "
                    + "exec python3 -m http.server 8080 --directory /tmp/www",
            ], timeout: .seconds(60))
        let binding = try #require(
            store.container(app).config["HostConfig"]["PortBindings"]["8080/tcp"].array.first)
        #expect(binding["HostIp"].string == "127.0.0.1", "the published port must stay on loopback")
        let port = try #require(UInt16(binding["HostPort"].string))
        reproStage(mode, "app-created", "host port \(port)")
        if mode == "overlap" {
            // apple/container#2051 requires bridge history. Prime default, then let the peer
            // take its old bridge name before the app returns, even on a fresh runtime.
            _ = try await reproCall(docker, ["start", app])
            _ = try await reproAwaitReady(curl, port: port, mode: mode, stage: "prime-default")
            _ = try await reproCall(docker, ["stop", "-t", "2", app])
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            try Task.checkCancellation()
            // Application VM + continuous host HTTP monitoring.
            group.addTask {
                defer { gateContinuation.finish() }
                // Overlap holds the VM start until the resolver runs; serial
                // starts immediately and releases the peer only once ready.
                if mode == "overlap" { try await reproAwaitGate(gate) }
                reproStage(mode, "app-start")
                _ = try await reproCall(docker, ["start", app])
                let ready = try await reproAwaitReady(curl, port: port, mode: mode, stage: "app-first-http")
                lastHostAttempt.withLock { $0 = ready }
                appReady.withLock { $0 = true }
                let captured = try await reproAppIdentity(store, runtime, app)
                identity.withLock { $0 = captured }
                if mode == "serial" {
                    reproStage(mode, "peer-released-after-app-ready")
                    gateContinuation.yield(())
                }
                var failures = 0
                while !stopMonitor.withLock({ $0 }) {
                    let probe = await reproProbe(curl, port: port)
                    lastHostAttempt.withLock { $0 = probe }
                    if probe.code != 0 || probe.body != reproMarker {
                        failures += 1
                        reproStage(mode, "host-http-loss", "curl exit \(probe.code), failure \(failures)")
                        // Two consecutive misses: a real loss, not one dropped
                        // connection. Only reachable after the first readiness.
                        if failures >= 2 {
                            throw APIError(
                                500,
                                "published loopback HTTP on 127.0.0.1:\(port) was lost after the first readiness: "
                                    + "curl exit \(probe.code), \(probe.error)")
                        }
                    } else {
                        failures = 0
                    }
                    if stopMonitor.withLock({ $0 }) { break }
                    try await Task.sleep(for: .milliseconds(250))
                }
                reproStage(mode, "app-monitor-stopped")
            }
            // Peer network, resolver and non-root client through the runtime.
            group.addTask {
                defer { gateContinuation.finish() }
                if mode == "serial" { try await reproAwaitGate(gate) }
                reproStage(mode, "network-create")
                try await peerRuntime.createNetwork(
                    name: network, internalOnly: false, subnet: "", labels: ["io.dockair.id": networkID])
                reproStage(mode, "resolver-start")
                try Data(reproCorefile.utf8).write(to: URL(fileURLWithPath: dnsDirectory + "/Corefile"))
                try await peerRuntime.create(resolver, network: network)
                _ = try await peerRuntime.start(resolverName)
                let first = try await reproResolverAddress(peerRuntime, resolverName)
                try writeResolverFile(resolvPath, contents: try resolverContents(first, config: [:]))
                if mode == "overlap" {
                    // Resolver is up: let the application VM start while the
                    // peer client is created and started right here.
                    reproStage(mode, "app-released-while-client-starts")
                    gateContinuation.yield(())
                }
                reproStage(mode, "client-start")
                try await peerRuntime.create(client, network: network)
                _ = try await peerRuntime.start(clientName)
                peerReady.withLock { $0 = true }
                reproStage(mode, "peer-ready")
            }
            // DNS data plane: two lookups around one resolver restart.
            group.addTask {
                defer { stopMonitor.withLock { $0 = true } }
                var waited = 0
                while !peerReady.withLock({ $0 }) {
                    guard waited < 300 else {
                        throw APIError(500, "the peer DNS network did not become ready before the bounded wait")
                    }
                    waited += 1
                    try await Task.sleep(for: .milliseconds(100))
                }
                let first = await reproLookup(container, clientName, attempts: 1)
                dnsCodes.withLock { $0["first"] = first.code }
                reproStage(mode, "dns-first", "exit \(first.code) answered \(first.answered)")
                if first.code != 0 || !first.answered {
                    Issue.record("first service DNS lookup lost the probe record (exit \(first.code))")
                    await report("dns-first-failure")
                }
                reproStage(mode, "resolver-restart")
                try await peerRuntime.stop(resolverName, seconds: 1, signal: nil)
                _ = try await peerRuntime.start(resolverName)
                let moved = try await reproResolverAddress(peerRuntime, resolverName)
                reproStage(mode, "resolver-file-update", moved.split(separator: "/").first.map(String.init) ?? "")
                try writeResolverFile(resolvPath, contents: try resolverContents(moved, config: [:]))
                let second = await reproLookup(container, clientName, attempts: 1)
                dnsCodes.withLock { $0["second"] = second.code }
                reproStage(mode, "dns-second", "exit \(second.code) answered \(second.answered)")
                if second.code != 0 || !second.answered {
                    Issue.record("second service DNS lookup lost the probe record (exit \(second.code))")
                    await report("dns-second-failure")
                }
            }
            // A throwing group's implicit drain does not surface child errors.
            // Consume results so setup failure cancels sibling waits promptly.
            for try await _ in group {}
        }
        // Shortly after the peer phase: the same data plane, still up.
        for attempt in 1...3 {
            let probe = await reproProbe(curl, port: port)
            lastHostAttempt.withLock { $0 = probe }
            guard probe.code == 0, probe.body == reproMarker else {
                await report("host HTTP unreachable after the peer phase")
                throw APIError(
                    500,
                    "published loopback HTTP on 127.0.0.1:\(port) was lost after the peer phase "
                        + "(attempt \(attempt)): curl exit \(probe.code), \(probe.error)")
            }
            if attempt < 3 { try await Task.sleep(for: .milliseconds(250)) }
        }
        reproStage(mode, "post-peer-http-ok")

        // The application is the same VM with the same start identity, and both
        // sides really are on the networks this run asked for.
        let ready = try #require(identity.withLock { $0 }, "the application never became ready")
        let record = try store.container(app)
        #expect(record.id == ready.id, "the application container ID changed across peer steps")
        #expect(record.runtimeName == ready.runtimeName, "the application native identity changed")
        #expect(record.runID == ready.runID, "the application run identity changed")
        #expect(record.observedStart == ready.observedStart, "the application start time changed")
        #expect(publishedHostPort() == port, "the published host port changed")
        let appNative = try await runtime.container(ready.runtimeName)
        #expect(appNative["configuration"]["id"].string == ready.runtimeName, "the native container was replaced")
        #expect(appNative["status"]["state"].string == "running", "the application is not running")
        let appAttachment = try await reproAttachment(runtime, ready.runtimeName)
        #expect(appAttachment.network == "default", "the application left the default bridge")
        let resolverAttachment = try await reproAttachment(peerRuntime, resolverName)
        let clientAttachment = try await reproAttachment(peerRuntime, clientName)
        #expect(resolverAttachment.network == network, "the resolver is on another network")
        #expect(clientAttachment.network == network, "the client is on another network")
        let subnet = try await reproSubnet(peerRuntime, network)
        reproStage(mode, "sdk-metadata", "subnet \(subnet)")
        for name in [resolverName, clientName] {
            #expect(try await peerRuntime.container(name)["status"]["state"].string == "running")
        }
        reproStage(mode, "resolver-lifecycle-complete", "peer teardown remains to be checked")

        // Peer teardown while the application VM keeps running. Each delete is
        // bracketed by a required host probe; the network delete also waits 2 s
        // so a delayed native attachment teardown cannot hide a real loss.
        reproStage(mode, "peer-teardown")
        try await requireHostHTTP("before-client-delete", port: port)
        guard await removePeerContainer(client) else {
            throw APIError(500, "the owned peer client could not be removed; see the recorded refusal")
        }
        try await requireHostHTTP("after-client-delete", port: port)
        guard await removePeerContainer(resolver) else {
            throw APIError(500, "the owned peer resolver could not be removed; see the recorded refusal")
        }
        try await requireHostHTTP("after-resolver-delete", port: port)
        guard await removePeerNetwork() else {
            throw APIError(500, "the owned peer network could not be removed; see the recorded refusal")
        }
        try await requireHostHTTP("after-network-delete", port: port)
        try await Task.sleep(for: .seconds(2))
        try await requireHostHTTP("network-delete-settled", port: port)
        #expect(try await reproNative(peerRuntime, clientName) == nil, "the peer client still exists")
        #expect(try await reproNative(peerRuntime, resolverName) == nil, "the peer resolver still exists")
        #expect(
            try await peerRuntime.networks().allSatisfy { $0["id"].string != network },
            "the peer network still exists")
        reproStage(mode, "peer-teardown-complete")
    } catch {
        failure = error
        await report("failure")
        reproStage(mode, "failure-before-cleanup")
    }
    // Both outcomes clean up idempotently through the same helpers and assert
    // the same SDK baseline, so a failed run still proves what it left behind.
    reproStage(mode, "teardown")
    await cleanup()
    reproStage(mode, "teardown-complete")
    #expect(store.snapshot().networks.isEmpty, "the private store still has networks")
    #expect(store.snapshot().volumes.isEmpty, "the private store still has volumes")
    do {
        let after = try await reproBaseline(runtime)
        // Only identities are compared: a foreign change is reported, never
        // repaired, because this test deletes only resources it owns.
        let containersMatch = after.containers == baseline.containers
        let networksMatch = after.networks == baseline.networks
        let imagesMatch = after.images == baseline.images
        if after != baseline { retainDirectory = true }
        #expect(containersMatch, "native container IDs or states changed; retaining the private baseline")
        #expect(networksMatch, "native network IDs changed; retaining the private baseline")
        #expect(imagesMatch, "native image identities changed; retaining the private baseline")
        if after == baseline { reproStage(mode, "inventory-unchanged") }
    } catch {
        retainDirectory = true
        if failure == nil {
            failure = error
        } else {
            Issue.record("the native baseline could not be read after cleanup; retaining private evidence")
        }
    }
    if let failure { throw failure }
}
