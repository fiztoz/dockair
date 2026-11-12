import Foundation
import Testing

@testable import DockAirCore

/// The outcome of one bounded host-side HTTP attempt at a published port.
private struct HostHTTPProbe {
    let code: Int32
    let body: String
    let error: String
}

/// Keep captured text printable and short. Failure evidence must never carry the
/// guest environment, image configuration or arbitrary file contents.
private func boundedText(_ data: Data, limit: Int = 256) -> String {
    let characters = String(decoding: data.prefix(limit), as: UTF8.self).map { character -> Character in
        guard let value = character.asciiValue, value == 9 || (32...126).contains(value) else { return "?" }
        return character
    }
    return String(characters).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Opt-in discriminator for the native agreement between published ports and
/// unrelated network lifecycles.
///
/// Goal: an application VM on the default bridge, with one loopback-published
/// HTTP port, stays reachable on the host while another project's custom
/// network, client and CoreDNS helper are created and removed through the same
/// private gateway. The test assumes nothing about the cause. It brackets every
/// mutating stage with a host HTTP probe and an identity check, and repeats the
/// whole lifecycle twice so a one-shot ordering effect is not enough to pass.
///
/// Cached images only: both references are resolved through the runtime, so a
/// miss fails the preflight instead of pulling, building, tagging or pruning.
/// Nothing shared is created, started or deleted: the store, unix socket,
/// Docker config, temp folder and every resource name belong to this test.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_PHASE2_NETWORK"] == "1"))
func nativePublishedPortSurvivesOtherNetworkLifecycle() async throws {
    let directory = try temporaryDirectory()
    var retainDirectory = false
    defer {
        if retainDirectory {
            print("native-network-isolation: cleanup incomplete; retained " + directory)
        } else {
            try? FileManager.default.removeItem(atPath: directory)
        }
    }
    let runtime = try await NativeRuntime()
    // Cache preflight through the runtime: a miss must fail here rather than
    // download a workload as a side effect of the run.
    _ = try await runtime.image("python:3.12-alpine")
    _ = try await runtime.image(serviceDNSImage)
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let socket = directory + "/docker.sock"
    let server = try await GatewayServer.start(gateway: gateway, socket: socket)
    // The Docker CLI reads and writes only this test's private directory, so no
    // user configuration, plugin, credential or shared temp folder is involved.
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["TMPDIR"] = directory + "/tmp"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    try privateDirectory(environment["TMPDIR"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let curl = ProcessRunner(binary: try executablePath("curl"))
    let image = "python:3.12-alpine"
    let marker = "dockair-native-isolation-ok"
    let suffix = String(newID().prefix(10))
    let app = "dockair-iso-app-" + suffix
    var lastHostAttempt: HostHTTPProbe?

    func call(_ arguments: [String], timeout: Duration = .seconds(180)) async throws -> String {
        let result = try await docker.run(arguments, timeout: timeout)
        guard result.code == 0 else {
            throw APIError(
                500,
                "docker \(arguments.joined(separator: " ")) exited \(result.code): "
                    + boundedText(result.stdout + result.stderr, limit: 512))
        }
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The host port DockAir allocated for the application's fixed guest port.
    func publishedHostPort() -> UInt16? {
        let bindings = (try? store.container(app))?.config["HostConfig"]["PortBindings"] ?? .null
        return UInt16(bindings["8080/tcp"].array.first?["HostPort"].string ?? "")
    }

    /// Typed, test-owned failure evidence: the application's own loopback and
    /// link state, this test's native attachments, and the private store's
    /// networks. Nothing here is read from the guest environment.
    func diagnostics(_ stage: String) async -> JSON {
        let native = try? await runtime.container(app)
        let attachments = (native?["status"]["networks"].array ?? []).map { attachment in
            JSON.object([
                "network": attachment["network"], "ipv4Address": attachment["ipv4Address"],
                "macAddress": attachment["macAddress"],
            ])
        }
        let networks = store.snapshot().networks.values.map { network in
            JSON.object([
                "name": network["Name"], "id": network["ID"], "serviceDNS": network["ServiceDNS"],
            ])
        }
        var result: JSON = [
            "stage": .string(stage),
            "appNativeID": native?["id"] ?? .null,
            "appState": native?["status"]["state"] ?? .null,
            "appRecord": (try? store.container(app)).map { .string($0.id) } ?? .null,
            "hostPort": publishedHostPort().map { .integer(Int64($0)) } ?? .null,
            "nativeAttachments": .array(attachments),
            "ownedNetworks": .array(networks),
        ]
        if let lastHostAttempt {
            result["hostCurlExit"] = .integer(Int64(lastHostAttempt.code))
            result["hostCurlError"] = .string(lastHostAttempt.error)
        }
        // Guest-scoped readiness through the container's own loopback address.
        if let loopback = try? await docker.run(
            [
                "exec", app, "python3", "-c",
                "import urllib.request;print(urllib.request.urlopen('http://127.0.0.1:8080/',timeout=2).read().decode())",
            ], timeout: .seconds(10))
        {
            result["guestLoopbackExit"] = .integer(Int64(loopback.code))
            result["guestLoopback"] = .string(boundedText(loopback.stdout + loopback.stderr))
        }
        if let link = try? await docker.run(
            ["exec", app, "sh", "-c", "cat /sys/class/net/eth0/operstate; ip -o -4 addr show dev eth0"],
            timeout: .seconds(10))
        {
            result["guestLink"] = .string(boundedText(link.stdout + link.stderr))
        }
        return result
    }

    func report(_ stage: String) async {
        if let data = try? await diagnostics(stage).data() {
            FileHandle.standardError.write(data + Data("\n".utf8))
        }
    }

    /// Fallback teardown. A resource is removed only when this test's private
    /// store names it *and* its native ownership label still matches, so no
    /// resource is ever selected by a broad name prefix.
    func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values {
            do {
                _ = try await gateway.deleteContainer(
                    Request(method: "DELETE", uri: "/containers/\(record.id)?force=true"), ref: record.id)
            } catch {
                retainDirectory = true
                Issue.record("owned container cleanup refused; retaining its private store")
            }
        }
        for record in store.snapshot().networks.values {
            // Never bypass ownership or foreign-attachment checks after a
            // refusal. Preserve the private ledger for a safe investigation.
            do { try await gateway.removeNetwork(record) } catch {
                retainDirectory = true
                Issue.record("owned network cleanup refused; retaining its private store")
            }
        }
    }

    do {
        // The application keeps the Docker default bridge and publishes only a
        // loopback port. Its whole HTTP workload lives in the guest's own /tmp.
        _ = try await call([
            "create", "--name", app, "--memory", "256m", "--cpus", "1", "-p", "127.0.0.1::8080", image, "sh", "-c",
            "mkdir -p /tmp/www; printf \(marker) > /tmp/www/index.html; "
                + "exec python3 -m http.server 8080 --directory /tmp/www",
        ])
        let binding = try #require(
            store.container(app).config["HostConfig"]["PortBindings"]["8080/tcp"].array.first)
        #expect(binding["HostIp"].string == "127.0.0.1", "the published port must stay on loopback")
        let port = try #require(UInt16(binding["HostPort"].string))
        _ = try await call(["start", app])
        // Identity that every later stage must leave untouched.
        let identity = try store.container(app)
        let appID = identity.id
        let appNativeID = identity.runtimeName
        let appRunID = try #require(identity.runID)
        let appObservedStart = identity.observedStart

        func probe() async -> HostHTTPProbe {
            do {
                let result = try await curl.run(
                    [
                        "--noproxy", "*", "--silent", "--show-error", "--fail", "--max-time", "2",
                        "http://127.0.0.1:\(port)/",
                    ], timeout: .seconds(8))
                return HostHTTPProbe(
                    code: result.code, body: String(decoding: result.stdout, as: UTF8.self),
                    error: boundedText(result.stderr))
            } catch is DeadlineExceeded {
                return HostHTTPProbe(code: -1, body: "", error: "curl exceeded its 8 s deadline")
            } catch {
                return HostHTTPProbe(code: -1, body: "", error: "curl could not run")
            }
        }

        /// Host reachability through the published loopback port, plus the
        /// identity of the one application VM. Used before and after every
        /// mutation, so a lost port or a replacement VM fails at the stage that
        /// caused it instead of at the end of the run.
        func requireReachable(_ stage: String, attempts: Int = 30) async throws {
            var last = HostHTTPProbe(code: -1, body: "", error: "no attempt")
            for attempt in 1...attempts {
                last = await probe()
                if last.code == 0, last.body == marker { break }
                if attempt < attempts { try await Task.sleep(for: .milliseconds(250)) }
            }
            lastHostAttempt = last
            guard last.code == 0, last.body == marker else {
                await report("host HTTP unreachable: " + stage)
                throw APIError(
                    500,
                    "published loopback HTTP on 127.0.0.1:\(port) is unreachable \(stage): "
                        + "curl exit \(last.code), \(last.error)")
            }
            #expect(publishedHostPort() == port, "the published host port changed \(stage)")
            let record = try store.container(app)
            let native = try await runtime.container(appNativeID)
            #expect(record.id == appID, "the application container ID changed \(stage)")
            #expect(record.runtimeName == appNativeID, "the application native identity changed \(stage)")
            #expect(record.runID == appRunID, "the application run identity changed \(stage)")
            #expect(record.observedStart == appObservedStart, "the application start time changed \(stage)")
            #expect(native["id"].string == appNativeID, "the native container was replaced \(stage)")
            #expect(native["status"]["state"].string == "running", "the application is not running \(stage)")
        }

        var owned: Set<String> = [app]
        try await requireReachable("after starting \(app)", attempts: 120)
        for cycle in 1...2 {
            let network = "dockair-iso-net-" + suffix + "-\(cycle)"
            let client = "dockair-iso-client-" + suffix + "-\(cycle)"
            owned.insert(network)
            owned.insert(client)
            try await requireReachable("before creating \(network)")
            print("native-network-isolation: cycle \(cycle) creating \(network)")
            _ = try await call(["network", "create", network])
            let networkID = try #require(
                store.snapshot().networks.values.first { $0["Name"].string == network }?["ID"].string)
            owned.insert(serviceDNSName(networkID))
            // The helper is lazy: it starts with the network's first container.
            #expect(store.snapshot().networks[networkID]?["ServiceDNS"].bool != true)
            try await requireReachable("after creating \(network)")
            _ = try await call([
                "run", "-d", "--name", client, "--network", network, "--memory", "256m", "--cpus", "1", image,
                "sleep", "600",
            ])
            let helper = serviceDNSName(networkID)
            #expect(store.snapshot().networks[networkID]?["ServiceDNS"].bool == true)
            let helperNative = try await runtime.container(helper)
            #expect(
                helperNative["configuration"]["labels"]["io.dockair.id"].string == networkID,
                "the service DNS helper must be owned by its network")
            #expect(
                helperNative["configuration"]["labels"]["io.dockair.service-dns"].string == networkID,
                "the service DNS helper must carry its network's helper label")
            #expect(helperNative["status"]["networks"].array.contains { $0["network"].string == network })
            try await requireReachable("after starting \(helper) for \(network)")
            _ = try await call(["rm", "-f", client])
            #expect(store.snapshot().containers.values.allSatisfy { $0.name != client })
            #expect(try await runtime.containers().allSatisfy { $0["id"].string != client })
            try await requireReachable("after removing \(client)")
            _ = try await call(["network", "rm", network])
            #expect(store.snapshot().networks[networkID] == nil)
            #expect(try await runtime.networks().allSatisfy { $0["id"].string != network })
            #expect(try await runtime.containers().allSatisfy { $0["id"].string != helper })
            #expect(!FileManager.default.fileExists(atPath: store.directory + "/dns/" + networkID))
            try await requireReachable("after removing \(network) and \(helper)")
        }
        // The application is still the same VM after both full lifecycles.
        try await requireReachable("after two network/client/helper lifecycles")
        #expect(store.snapshot().containers.count == 1, "only the application should remain")
        _ = try await call(["rm", "-f", app])
        await server.stop()
        #expect(store.snapshot().containers.isEmpty)
        #expect(store.snapshot().networks.isEmpty)
        #expect(store.snapshot().volumes.isEmpty)
        #expect(try await runtime.containers().allSatisfy { !owned.contains($0["id"].string) })
        #expect(try await runtime.networks().allSatisfy { !owned.contains($0["id"].string) })
        await cleanup()
        #expect(store.snapshot().containers.isEmpty)
        #expect(store.snapshot().networks.isEmpty)
    } catch {
        await report("failure")
        await cleanup()
        throw error
    }
}
