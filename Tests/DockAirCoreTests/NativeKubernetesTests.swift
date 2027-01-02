import Darwin
import Foundation
import Testing

@testable import DockAirCore

private let enabled =
    ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
    && ProcessInfo.processInfo.environment["DOCKAIR_TEST_K8S"] == "1"

private func dockairBinary() -> String {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    return ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"]
        ?? root.appendingPathComponent(".build/debug/dockair").path
}

/// A long-running CLI command that takes signals, unlike `ProcessRunner`, which only kills.
private struct Command {
    let process = Process()
    private let output = Pipe()

    init(_ binary: String, _ arguments: [String], _ environment: [String: String]) throws {
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        try process.run()
    }

    func readOutput() throws -> Data {
        let handle = output.fileHandleForReading
        var event = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&event, 1, 0) > 0 else { return Data() }
        return handle.availableData
    }

    /// The port from "Forwarding 127.0.0.1:PORT -> ...".
    func port() async throws -> Int {
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let match = try #require(line.firstMatch(of: #/127\.0\.0\.1:([0-9]+) -> /#), "no forward: \(line)")
        return try #require(Int(match.1))
    }

    func exit(_ limit: Duration) async throws -> Int32 {
        try await eventually(timeout: limit) { !process.isRunning }
        return process.terminationStatus
    }
}

/// Compare actual kernel boot IDs: a scheduling gate alone does not prove VM isolation.
@Test(.enabled(if: enabled && ProcessInfo.processInfo.environment["DOCKAIR_TEST_K8S_ISOLATED"] == "1"))
func nativeKubernetesIsolatedPod() async throws {
    let env = ProcessInfo.processInfo.environment
    let runtime = try #require(env["DOCKAIR_TEST_RUNTIME"])
    let kubectl = try executablePath(env["DOCKAIR_TEST_KUBECTL"] ?? "kubectl")
    let directory = try temporaryDirectory()
    var environment = env.filter { ["PATH", "HOME", "USER", "TMPDIR"].contains($0.key) }
    environment["DOCKAIR_HOME"] = directory
    environment["DOCKAIR_CONTAINER"] = runtime
    environment["KUBECONFIG"] = directory + "/unused"
    let cli = ProcessRunner(binary: dockairBinary(), environment: environment)
    let client = ProcessRunner(binary: kubectl, environment: environment)
    let native = ProcessRunner(binary: runtime, environment: environment)
    let name = "test-" + String(newID().prefix(10))
    func text(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func run(_ args: [String]) async throws -> String {
        text(try await cli.checked(["k8s"] + args, timeout: .seconds(800)))
    }
    do {
        _ = try await run(["create", "--name", name, "--cpus", "2", "--memory", "3g"])
        let path = try await run(["kubeconfig", name])
        let options = ["--kubeconfig=" + path, "--cache-dir=" + directory + "/cache", "--request-timeout=15s"]
        func pod(_ key: String) async throws -> JSON {
            try JSON.decode(await client.checked(options + ["get", "pod/" + key, "-o", "json"]))
        }
        let node = try #require(
            try await run(["status", name]).firstMatch(of: /Native name: (dockair-k8s-[a-f0-9-]+)/)?.1)
        let boot = "/proc/sys/kernel/random/boot_id"
        let nodeBoot = text(try await native.checked(["exec", String(node), "cat", boot]))
        let image = "docker.io/library/python:3.12-alpine"
        let probe = "import os; assert set(os.listdir('/sys/class/net')) <= {'lo'}; print(open('\(boot)').read())"
        let job = ["isolated-run", name, "probe", image, "/usr/local/bin/python3", "-c", probe]
        let guestBoot = try await run(job)
        try #require(UUID(uuidString: nodeBoot) != nil && UUID(uuidString: guestBoot) != nil)
        #expect(nodeBoot != guestBoot)
        let result = try await pod("probe")
        #expect(result["status"]["phase"] == "Succeeded")
        #expect(result["status"]["reason"] == "ExitCode0")
        #expect(result["spec"]["nodeName"] == .null)
        let vm = try #require(result["status"]["message"].string.firstMatch(of: /dockair-job-[a-f0-9-]+/))
        #expect(try await native.run(["inspect", String(vm.0)]).code != 0)
        let failure = try await cli.run(["k8s", "isolated-run", name, "err", image, "/bin/sh", "-c", "exit 17"])
        #expect(failure.code == 17)
        let failed = try await pod("err")
        #expect(failed["status"]["phase"] == "Failed")
        #expect(failed["status"]["reason"] == "ExitCode17")
        let emit = #"""
            import socket, sys, threading, time
            server = socket.socket()
            server.bind(('127.0.0.1', 8080))
            server.listen()
            print(open('/proc/sys/kernel/random/boot_id').read().strip())
            print('first')
            print('second', file=sys.stderr)
            def ticker():
                while True:
                    time.sleep(1)
                    print('tick')
            threading.Thread(target=ticker, daemon=True).start()
            while True:
                conn, _ = server.accept()
                with conn:
                    conn.sendall(b'!')
                    data = conn.makefile('rb').read()
                    if data:
                        conn.sendall(data[::-1])
            """#
        let runner = try Command(
            dockairBinary(), ["k8s", "isolated-run", name, "wait", image, "/usr/local/bin/python3", "-u", "-c", emit],
            environment)
        defer { if runner.process.isRunning { runner.process.interrupt() } }
        try await eventually {
            guard runner.process.isRunning else { throw APIError(502, "isolated runner exited before cancellation") }
            let current = try? await pod("wait")
            return current?["status"]["phase"] == "Running"
        }
        let logs = ["k8s", "isolated-logs", name, "wait"]
        let output = try await cli.checked(logs)
        #expect(text(output).contains("first"))
        #expect(text(output).contains("second"))
        let tail = try await cli.checked(logs + ["--tail", "1"])
        #expect(text(tail).split(separator: "\n").count == 1)
        let follower = try Command(dockairBinary(), logs + ["--tail", "0", "-f"], environment)
        defer { if follower.process.isRunning { follower.process.interrupt() } }
        var followed = Data()
        try await eventually {
            guard follower.process.isRunning else { throw APIError(502, "isolated log reader exited early") }
            followed.append(try follower.readOutput())
            return followed.contains(Data("tick\n".utf8))
        }
        #expect(!text(followed).contains("first"))
        follower.process.interrupt()
        #expect(try await follower.exit(.seconds(10)) == 130)
        #expect(runner.process.isRunning)
        let execute = ["k8s", "isolated-exec", name, "wait"]
        let execBoot = text(try await cli.checked(execute + ["/bin/cat", boot]))
        #expect(UUID(uuidString: execBoot) != nil)
        #expect(text(output).split(separator: "\n").contains(Substring(execBoot)))
        let input = Pipe()
        try input.fileHandleForWriting.write(contentsOf: Data("from-host\n".utf8))
        try input.fileHandleForWriting.close()
        let echo = "read -r line; echo \"$line\"; echo separate >&2; exit 23"
        let attached = try await cli.run(
            ["k8s", "isolated-exec", "-i", name, "wait", "/bin/sh", "-c", echo], stdin: input.fileHandleForReading)
        #expect(attached.code == 23)
        #expect(text(attached.stdout) == "from-host")
        #expect(text(attached.stderr) == "separate")
        let sleeper = "echo $$; exec /bin/sleep 60"
        let session = try Command(dockairBinary(), execute + ["/bin/sh", "-c", sleeper], environment)
        defer { if session.process.isRunning { session.process.interrupt() } }
        var pidLine = Data()
        try await eventually {
            guard session.process.isRunning else { throw APIError(502, "exec ended before interruption") }
            pidLine.append(try session.readOutput())
            return pidLine.contains(10)
        }
        let guestPID = try #require(Int(text(pidLine)))
        session.process.interrupt()
        #expect(try await session.exit(.seconds(10)) == 130)
        let gone = try await cli.run(execute + ["/bin/sh", "-c", "test ! -d /proc/\(guestPID)"])
        #expect(gone.code == 0)
        let forward = try Command(dockairBinary(), ["k8s", "isolated-forward", name, "wait", ":8080"], environment)
        defer { if forward.process.isRunning { forward.process.interrupt() } }
        let port = try await forward.port()
        for length in [5, 131_072] {
            let bytes = Data((0..<length).map { UInt8(truncatingIfNeeded: $0) })
            let result = try await exchange(port, bytes)
            try #require(result.count == bytes.count + 1)
            #expect(result.first == 33 && result.dropFirst().elementsEqual(bytes.reversed()))
        }
        let openClient = try connected(port)
        defer { close(openClient) }
        var greeting: UInt8 = 0
        try #require(recv(openClient, &greeting, 1, 0) == 1 && greeting == 33)
        let interfaces = try await cli.checked(execute + ["/bin/ls", "/sys/class/net"])
        #expect(text(interfaces) == "lo")
        forward.process.interrupt()
        #expect(try await forward.exit(.seconds(10)) == 130)
        #expect(refuses(port))
        #expect(recv(openClient, &greeting, 1, 0) == 0)
        #expect(runner.process.isRunning)
        #expect(try await pod("wait")["status"]["phase"] == "Running")
        #expect(try await cli.run(["k8s", "isolated-clean", name]).code != 0)
        runner.process.interrupt()
        #expect(try await runner.exit(.seconds(30)) != 0)
        let interrupted = try await pod("wait")
        #expect(interrupted["status"]["phase"] == "Failed")
        #expect(interrupted["status"]["reason"] == "Interrupted")
        #expect(try await cli.run(logs).code != 0)
        #expect(try await cli.run(execute + ["/bin/true"]).code != 0)
        _ = try await run(["isolated-clean", name])
        _ = try await run(["isolated-volume", "create", name, "cache"])
        let disks = try await run(["isolated-volume", "list", name])
        let diskID = try #require(disks.firstMatch(of: /cache\tverified\t(dockair-disk-[a-f0-9-]+)/)?.1)
        let mounted = ["isolated-run", "--volume", "cache", name]
        let marker = UUID().uuidString
        let write = "set -e; echo \(marker) > /data/value; sync; cat \(boot)"
        let writer = try await run(mounted + ["writer", image, "/bin/sh", "-c", write])
        try #require(UUID(uuidString: writer) != nil)
        _ = try await run(["isolated-clean", name])
        try #require(try await cli.run(["k8s", "delete", name]).code != 0)
        let read = "set -e; test \"$(cat /data/value)\" = \(marker); cat \(boot)"
        let reader = try await run(mounted + ["reader", image, "/bin/sh", "-c", read])
        #expect(UUID(uuidString: reader) != nil && reader != writer)
        #expect(try await run(["isolated-volume", "list", name]) == disks)
        _ = try await run(["isolated-volume", "delete", name, "cache"])
        #expect(try await native.run(["volume", "inspect", String(diskID)]).code != 0)
        _ = try await run(["delete", name])
    } catch {
        _ = try? await run(["isolated-clean", name])
        _ = try? await run(["isolated-volume", "delete", name, "cache"])
        if (try? await run(["delete", name])) != nil {
            try? FileManager.default.removeItem(atPath: directory)
        } else {
            Issue.record("preserved private cluster \(name) in \(directory)")
        }
        throw error
    }
    try FileManager.default.removeItem(atPath: directory)
}

/// Exercise admission, scheduling and CRI separately. Never remove a real isolated job's gate.
@Test(.enabled(if: enabled && ProcessInfo.processInfo.environment["DOCKAIR_TEST_K8S_SCHEDULING"] == "1"))
func nativeKubernetesScheduling() async throws {
    try await withProbeCluster { client, options, directory, _, _ in
        try await probeScheduling(client, options, directory)
    }
}

@Test(.enabled(if: enabled && ProcessInfo.processInfo.environment["DOCKAIR_TEST_K8S_DASHBOARD"] == "1"))
func nativeKubernetesDashboard() async throws {
    try await withProbeCluster { _, _, directory, name, environment in
        let api = Kubernetes(directory: directory, binary: environment["DOCKAIR_CONTAINER"])
        let clusters = try await api.dashboardClusters()
        let cluster = try #require(clusters.first)
        try #require(cluster.name == name && cluster.verified && cluster.control == "running")
        let report = try await api.dashboardDoctor(cluster)
        #expect(report.contains("API server: ready"))
        for kind in Kubernetes.DashboardKind.allCases {
            let rows = try await api.dashboardRows(cluster, kind: kind, namespace: "kube-system")
            switch kind {
            case .nodes: #expect(rows.contains { $0.status == "Ready" })
            case .namespaces: #expect(rows.contains { $0.name == "default" })
            case .pods:
                #expect(rows.contains { $0.name.hasPrefix("kube-controller-manager-") && $0.name.utf8.count > 63 })
                let dns = try #require(rows.first { $0.containers.contains("coredns") && $0.status == "Running" })
                let output = try await api.dashboardLogs(cluster, pod: dns, container: "coredns")
                let size = output.utf8.count
                #expect(size > 0 && size <= 256 * 1024)
            case .deployments: #expect(rows.contains { $0.name == "coredns" })
            case .services: #expect(rows.contains { $0.name == "kube-dns" })
            case .persistentvolumes, .persistentvolumeclaims: #expect(rows.isEmpty)
            }
        }
    }
}

private func withProbeCluster(
    dedicatedWorker: Bool = false,
    _ probe: (ProcessRunner, [String], String, String, [String: String]) async throws -> Void
) async throws {
    let env = ProcessInfo.processInfo.environment
    let runtime = try #require(env["DOCKAIR_TEST_RUNTIME"])
    let kubectl = try executablePath(env["DOCKAIR_TEST_KUBECTL"] ?? "kubectl")
    let directory = try temporaryDirectory()
    var environment = env.filter { ["PATH", "HOME", "USER", "TMPDIR"].contains($0.key) }
    environment["DOCKAIR_HOME"] = directory
    environment["DOCKAIR_CONTAINER"] = runtime
    environment["KUBECONFIG"] = directory + "/unused"
    let cli = ProcessRunner(binary: dockairBinary(), environment: environment)
    let client = ProcessRunner(binary: kubectl, environment: environment)
    let name = "test-" + String(newID().prefix(10))
    do {
        var create = ["k8s", "create", "--name", name, "--cpus", "2", "--memory", "3g"]
        if dedicatedWorker { create += ["--workers", "1"] }
        _ = try await cli.checked(create, timeout: .seconds(800))
        let config = try await cli.checked(["k8s", "kubeconfig", name])
        let path = String(decoding: config, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // Foundation can standardize an existing /private/tmp directory to /tmp on macOS.
        let clusters = Kubernetes(directory: directory, binary: runtime)
        let id = try clusters.record(name).id
        let expected = directory + "/k8s/" + id + ".yaml"
        let resolved = try #require(realpath(path, nil))
        defer { free(resolved) }
        try #require(String(cString: resolved) == expected && clusters.privateFile(path))
        let options = ["--kubeconfig=" + path, "--cache-dir=" + directory + "/cache", "--request-timeout=15s"]
        try await probe(client, options, directory, name, environment)
    } catch {
        if (try? await cli.checked(["k8s", "delete", name], timeout: .seconds(800))) != nil {
            try? FileManager.default.removeItem(atPath: directory)
        } else {
            Issue.record("preserved private cluster \(name) in \(directory)")
        }
        throw error
    }
    _ = try await cli.checked(["k8s", "delete", name], timeout: .seconds(800))
    try FileManager.default.removeItem(atPath: directory)
}

/// A worker outage leaves the offline VM reachable. Losing the control plane breaks Pod verification.
@Test(.enabled(if: enabled && ProcessInfo.processInfo.environment["DOCKAIR_TEST_K8S_JOB_RECOVERY"] == "1"))
func nativeKubernetesIsolatedRecovery() async throws {
    try await withProbeCluster(dedicatedWorker: true) { client, options, directory, name, environment in
        let binary = dockairBinary()
        let runtime = try #require(environment["DOCKAIR_CONTAINER"])
        let native = ProcessRunner(binary: runtime, environment: environment)
        let cli = ProcessRunner(binary: binary, environment: environment)
        let clusters = Kubernetes(directory: directory, binary: runtime)
        let original = try clusters.record(name)
        try #require(original.identity?.worker != nil)
        func run(_ args: [String]) async throws -> String {
            let data = try await cli.checked(["k8s"] + args, timeout: .seconds(800))
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func pod() async throws -> JSON {
            try JSON.decode(await client.checked(options + ["get", "pod/writer", "-n", "default", "-o", "json"]))
        }
        func boots() async throws -> [UUID] {
            var result = [UUID]()
            for node in original.nodeIDs {
                let boot = try await clusters.runtime.bootID(node, original.root)
                result.append(try #require(boot))
            }
            return result
        }
        func stopNode(_ node: String, state: String) async throws {
            let current = try clusters.record(name)
            let live = try await clusters.runtime.inventory()
            try #require(current.uuid == original.uuid && original.owned(live) && original.nodeIDs.contains(node))
            let shutdown = ["exec", node, "systemctl", "poweroff", "--force", "--force"]
            _ = try? await native.run(shutdown, timeout: .seconds(10))
            try await eventually(timeout: .seconds(20)) {
                try await run(["status", name]).contains("State: " + state)
            }
        }
        let before = try await boots()
        let image = "docker.io/library/python:3.12-alpine"
        let marker = UUID().uuidString
        let script = """
            import os, socket
            server = socket.socket()
            server.bind(('127.0.0.1', 8080))
            server.listen()
            with open('/data/runs', 'a') as log:
                print('\(marker)', open('/proc/sys/kernel/random/boot_id').read().strip(), file=log)
            os.sync()
            print('synced')
            conn, _ = server.accept()
            conn.sendall(b'!')
            while conn.recv(1):
                conn.sendall(b'+')
            """
        _ = try await run(["isolated-volume", "create", name, "cache"])
        let disk = try await run(["isolated-volume", "list", name])
        try #require(disk.contains("cache\tverified\tdockair-disk-"))
        let mounted = ["isolated-run", "--volume", "cache", name]
        let args = ["k8s"] + mounted + ["writer", image, "/usr/local/bin/python3", "-u", "-c", script]
        let runner = try Command(binary, args, environment)
        defer { if runner.process.isRunning { runner.process.interrupt() } }
        try await eventually {
            guard runner.process.isRunning else { throw APIError(502, "writer exited early") }
            let current = try? await pod()
            return current?["status"]["phase"] == "Running"
        }
        let active = try clusters.record(name)
        let job = try #require(active.isolated)
        try #require(job.volume != nil && job.volume == active.volumes?["cache"])
        let logs = ["k8s", "isolated-logs", name, "writer", "-f"]
        let follower = try Command(binary, logs, environment)
        defer { if follower.process.isRunning { follower.process.interrupt() } }
        var output = Data()
        try await eventually {
            output.append(try follower.readOutput())
            return String(decoding: output, as: UTF8.self).contains("synced")
        }
        let exec = ["k8s", "isolated-exec", name, "writer"]
        let session = try Command(binary, exec + ["/bin/sh", "-c", "echo attached; exec sleep 300"], environment)
        defer { if session.process.isRunning { session.process.interrupt() } }
        var attached = Data()
        try await eventually {
            attached.append(try session.readOutput())
            return String(decoding: attached, as: UTF8.self).contains("attached")
        }
        let forward = try Command(binary, ["k8s", "isolated-forward", name, "writer", ":8080"], environment)
        defer { if forward.process.isRunning { forward.process.interrupt() } }
        let port = try await forward.port()
        let socket = try connected(port)
        defer { close(socket) }
        var byte: UInt8 = 0
        try #require(recv(socket, &byte, 1, 0) == 1 && byte == 33)
        try await stopNode(original.workerID, state: "degraded")
        try #require(send(socket, &byte, 1, 0) == 1)
        try #require(recv(socket, &byte, 1, 0) == 1 && byte == 43)
        let boot = "/proc/sys/kernel/random/boot_id"
        let writer = try await run(["isolated-exec", name, "writer", "/bin/cat", boot])
        try #require(UUID(uuidString: writer) != nil && follower.process.isRunning && session.process.isRunning)
        try await stopNode(original.id, state: "stopped")
        #expect(try await runner.exit(.seconds(30)) != 0)
        _ = try await follower.exit(.seconds(10))
        #expect(try await session.exit(.seconds(10)) != 0)
        #expect(try await forward.exit(.seconds(10)) != 0)
        #expect(refuses(port))
        let end = recv(socket, &byte, 1, 0)
        #expect(end == 0 || (end < 0 && errno == ECONNRESET))
        let pending = try clusters.record(name)
        try #require(pending.isolated?.nonce == job.nonce && pending.isolated?.uid == job.uid)
        let inventory = try await clusters.runtime.inventory()
        try #require(inventory.absent(job.vm))
        #expect(try await cli.run(["k8s", "isolated-volume", "delete", name, "cache"]).code != 0)
        #expect(try await run(["isolated-volume", "list", name]) == disk)

        // Interrupt the first start between boots, then resume with a new CLI process and the pending receipt.
        let start = try Command(binary, ["k8s", "start", name], environment)
        defer { if start.process.isRunning { start.process.interrupt() } }
        try await eventually { try await run(["status", name]).contains("State: degraded") }
        start.process.interrupt()
        try #require(try await start.exit(.seconds(20)) == 130)
        _ = try await run(["doctor", name, "--repair"])
        let after = try await boots()
        #expect(after.count == 2 && Set(before).isDisjoint(with: after))
        let recovered = try clusters.record(name)
        try #require(recovered.isolated?.nonce == job.nonce && recovered.volumes == active.volumes)
        for _ in 0..<2 { _ = try await run(["isolated-clean", name]) }
        let terminal = try await pod()
        #expect(UUID(uuidString: terminal["metadata"]["uid"].string) == job.uid)
        #expect(terminal["status"]["phase"] == "Failed" && terminal["status"]["reason"] == "Interrupted")
        #expect(try await cli.run(exec + ["/bin/true"]).code != 0)
        let read = "set -e; test \"$(cat /data/runs)\" = '\(marker) \(writer)'; cat \(boot)"
        let reader = try await run(mounted + ["reader", image, "/bin/sh", "-c", read])
        try #require(UUID(uuidString: reader) != nil && reader != writer)
        try #require(try await run(["isolated-volume", "list", name]) == disk)
        _ = try await run(["isolated-volume", "delete", name, "cache"])
    }
}

@Test(.enabled(if: enabled && ProcessInfo.processInfo.environment["DOCKAIR_TEST_K8S_BALANCER"] == "1"))
func nativeKubernetesLoadBalancer() async throws {
    try await withProbeCluster { client, options, directory, name, environment in
        func kube(_ args: [String]) async throws -> Data {
            try await client.checked(options + args, timeout: .seconds(120))
        }
        let serve = "hostname > /tmp/pod; exec httpd -f -p 8080 -h /tmp"
        _ = try await kube([
            "create", "deployment", "web", "--image=docker.io/library/busybox:1.37.0", "--replicas=2", "--", "sh",
            "-c", serve,
        ])
        let manifest: JSON = [
            "apiVersion": "v1", "kind": "Service", "metadata": ["name": "local-web"],
            "spec": [
                "type": "LoadBalancer", "selector": ["app": "web"],
                "ports": [
                    ["name": "one", "port": 80, "targetPort": 8080],
                    ["name": "two", "port": 8081, "targetPort": 8080],
                ],
            ],
        ]
        let file = URL(fileURLWithPath: directory + "/service.json")
        try manifest.data().write(to: file)
        _ = try await kube(["create", "-f", file.path])
        _ = try await kube(["rollout", "status", "deployment/web", "--timeout=90s"])
        let get = ["get", "service/local-web", "-o", "json"]
        let before = try JSON.decode(await kube(get))
        let args = ["k8s", "load-balancer", name, "local-web", "--ephemeral"]
        let command = try Command(dockairBinary(), args, environment)
        defer { if command.process.isRunning { command.process.interrupt() } }
        var output = Data()
        try await eventually {
            output.append(try command.readOutput())
            return output.filter { $0 == 10 }.count == 2 || !command.process.isRunning
        }
        let lines = String(decoding: output, as: UTF8.self).split(separator: "\n")
        try #require(lines.count == 2)
        let curl = ProcessRunner(binary: "/usr/bin/curl", environment: environment)
        var ports = [Int]()
        for (line, expected) in zip(lines, [80, 8081]) {
            let mapping = #/Forwarding 127\.0\.0\.1:([0-9]+) -> default/local-web:([0-9]+)/#
            let match = try #require(line.wholeMatch(of: mapping))
            let port = try #require(Int(match.1))
            #expect(Int(match.2) == expected)
            ports.append(port)
            let args = ["--noproxy", "*", "-fsS", "--max-time", "10", "http://127.0.0.1:\(port)/pod"]
            let data = try await curl.checked(args)
            #expect(String(decoding: data, as: UTF8.self).hasPrefix("web-"))
        }
        let after = try JSON.decode(await kube(get))
        #expect(after["metadata"]["uid"] == before["metadata"]["uid"])
        #expect(after["spec"] == before["spec"] && after["status"] == before["status"])
        _ = try await kube(["delete", "service/local-web"])
        #expect(try await command.exit(.seconds(20)) != 0)
        #expect(ports.allSatisfy { refuses($0) })
    }
}

private func probeScheduling(_ client: ProcessRunner, _ options: [String], _ directory: String) async throws {
    func query(_ args: [String]) async throws -> JSON {
        try JSON.decode(await client.checked(options + args + ["-o", "json"]))
    }
    let file = URL(fileURLWithPath: directory + "/probe.json")
    let handler = "dockair-absent-" + String(newID().prefix(10))
    let nodes = try await query(["get", "nodes"])["items"].array
    let node = try #require(nodes.first)
    let handlers = node["status"]["runtimeHandlers"].array.map { $0["name"].string }
    try #require(nodes.count == 1 && handlers.contains("runc") && !handlers.contains(handler))
    let image = "example.invalid/dockair/never:" + handler
    var control = try IsolatedPod.manifest("control", image: image, command: ["/bin/false"])
    control["spec"]["schedulerName"] = "default-scheduler"
    control["spec"]["runtimeClassName"] = .string(handler)
    try control.data().write(to: file)
    let rejected = try await client.run(options + ["create", "--dry-run=server", "-f", file.path])
    let message = String(decoding: rejected.stderr, as: UTF8.self).lowercased()
    try #require(rejected.code != 0 && message.contains(handler) && message.contains("not found"))
    let runtimeClass: JSON = [
        "apiVersion": "node.k8s.io/v1", "kind": "RuntimeClass", "metadata": ["name": .string(handler)],
        "handler": .string(handler),
    ]
    try runtimeClass.data().write(to: file)
    _ = try await query(["create", "-f", file.path])
    var custom = control
    custom["metadata"]["name"] = "custom"
    custom["spec"]["schedulerName"] = "dockair-isolated"
    var uids = [String: String]()
    for manifest in [custom, control] {
        try manifest.data().write(to: file)
        let pod = try await query(["create", "-f", file.path])
        let uid = pod["metadata"]["uid"].string
        try #require(UUID(uuidString: uid) != nil && pod["spec"]["nodeName"] == .null)
        try #require(pod["spec"]["schedulingGates"] == manifest["spec"]["schedulingGates"])
        uids[pod["metadata"]["name"].string] = uid
    }
    try await eventually {
        let controlPod = try await query(["get", "pod/control"])
        let gated = controlPod["status"]["conditions"].array.contains {
            $0["type"] == "PodScheduled" && $0["status"] == "False" && $0["reason"] == "SchedulingGated"
        }
        if !gated { try await Task.sleep(for: .milliseconds(250)) }
        return gated
    }
    // Remove the custom gate first so the control's later scheduling proves the scheduler was active.
    for key in ["custom", "control"] {
        let uid = try #require(uids[key])
        let patch =
            #"[{"op":"test","path":"/metadata/uid","value":"\#(uid)"},"#
            + #"{"op":"remove","path":"/spec/schedulingGates"}]"#
        _ = try await query(["patch", "pod/" + key, "--type=json", "-p", patch])
    }
    let uid = try #require(uids["control"])
    try await eventually {
        let events = try await query(["get", "events", "--field-selector=involvedObject.uid=" + uid])
        let failed = events["items"].array.contains { event in
            let text = event["message"].string
            return event["reason"] == "FailedCreatePodSandBox" && text.contains(handler) && text.contains("no runtime")
        }
        if !failed { try await Task.sleep(for: .milliseconds(250)) }
        return failed
    }
    for key in ["custom", "control"] {
        let pod = try await query(["get", "pod/" + key])
        #expect(pod["metadata"]["uid"].string == uids[key])
        #expect(pod["spec"]["schedulingGates"].array.isEmpty)
        #expect(pod["spec"]["runtimeClassName"].string == handler)
        #expect(pod["spec"]["nodeName"] == (key == "custom" ? .null : node["metadata"]["name"]))
        #expect(pod["status"]["phase"] == "Pending")
        #expect(pod["status"]["containerStatuses"].array.allSatisfy { $0["containerID"] == .null })
    }
}

/// One real VM, managed by separate CLI processes with a private ownership store.
@Test(.enabled(if: enabled))
func nativeKubernetesLifecycle() async throws {
    try await verifyClusterLifecycle(dedicatedWorker: false)
}

/// Two VMs: a tainted control plane and a separate worker with its own image store.
@Test(.enabled(if: enabled && ProcessInfo.processInfo.environment["DOCKAIR_TEST_K8S_WORKER"] == "1"))
func nativeKubernetesDedicatedWorker() async throws {
    try await verifyClusterLifecycle(dedicatedWorker: true)
}

/// Simulate a host outage using only the two VMs belonging to this test.
@Test(.enabled(if: enabled && ProcessInfo.processInfo.environment["DOCKAIR_TEST_K8S_RECOVERY"] == "1"))
func nativeKubernetesTwoNodeRecovery() async throws {
    try await verifyClusterLifecycle(dedicatedWorker: true, wholeCluster: true)
}

private func verifyClusterLifecycle(dedicatedWorker: Bool, wholeCluster: Bool = false) async throws {
    let env = ProcessInfo.processInfo.environment
    let binary = dockairBinary()
    let kubectl = try executablePath(env["DOCKAIR_TEST_KUBECTL"] ?? "kubectl")
    let directory = try temporaryDirectory()
    let untouched = URL(fileURLWithPath: directory + "/existing")
    let marker = Data("apiVersion: v1\nkind: Config\ncurrent-context: unrelated\n".utf8)
    try marker.write(to: untouched)
    var environment = env.filter { ["PATH", "HOME", "USER", "TMPDIR"].contains($0.key) }
    environment["DOCKAIR_HOME"] = directory
    environment["DOCKAIR_CONTAINER"] = env["DOCKAIR_TEST_RUNTIME"]
    environment["KUBECONFIG"] = untouched.path
    let cli = ProcessRunner(binary: binary, environment: environment)
    let client = ProcessRunner(binary: kubectl, environment: environment)
    let name = "test-" + String(newID().prefix(10))

    func run(_ args: [String]) async throws -> String {
        let output = try await cli.checked(["k8s"] + args, timeout: .seconds(800))
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    let images = try await NativeRuntime()
    for reference in ["alpine:3.22", pinnedBuilderImage] { try await ensureNativeImage(images, reference) }
    let local = "localhost/dockair-test/\(name):dev"

    do {
        var create = ["create", "--name", name, "--cpus", "2", "--memory", "3g"]
        if dedicatedWorker { create += ["--workers", "1"] }
        _ = try await run(create)
        let status = try await run(["status", name])
        #expect(status.contains("State: running"))
        #expect(status.contains("Kubeconfig: available"))
        #expect(try await run(["list"]).contains(name + "\trunning\t"))
        let path = try await run(["kubeconfig", name])
        let options = ["--kubeconfig=" + path, "--cache-dir=" + directory + "/cache", "--request-timeout=15s"]
        let ready = try await client.run(options + ["get", "--raw=/readyz"])
        #expect(ready.code == 0 && ready.stdout == Data("ok".utf8))
        let foreign = try await cli.run(["k8s", "delete", name, "--data-dir", directory + "/other"])
        #expect(foreign.code != 0)
        #expect(try await run(["status", name]).contains("State: running"))

        func kube(_ args: [String]) async throws -> String {
            String(decoding: try await client.checked(options + args, timeout: .seconds(120)), as: UTF8.self)
        }
        func forward(_ service: String) async throws -> (command: Command, port: Int) {
            let command = try Command(binary, ["k8s", "forward", name, service, ":80"], environment)
            return (command, try await command.port())
        }
        let curl = ProcessRunner(binary: "/usr/bin/curl")
        func fetch(_ port: Int) async throws -> String {
            let args = ["--silent", "--show-error", "--max-time", "10", "http://127.0.0.1:\(port)/pod"]
            return String(decoding: try await curl.checked(args), as: UTF8.self)
        }
        var native = ""
        var worker = ""
        if dedicatedWorker {
            let line = try #require(status.split(separator: "\n").first { $0.hasPrefix("Native name: ") })
            native = String(line.dropFirst("Native name: ".count))
            worker = native + "-worker-1"
            try #require(status.contains("Worker: " + worker))
            _ = try await kube(["wait", "--for=condition=Ready", "node", "--all", "--timeout=90s"])
            let nodes = try await kube(["get", "nodes", "-o", "name"])
            let expected = ["node/" + native, "node/" + worker].sorted()
            try #require(nodes.split(separator: "\n").map(String.init).sorted() == expected)
        }
        let twins = ["get", "services", "--selector=app.kubernetes.io/managed-by=dockair", "--output=name"]
        let serve = "hostname > /tmp/pod; exec httpd -f -p 8080 -h /tmp"
        _ = try await kube([
            "create", "deployment", "web", "--image=docker.io/library/busybox:1.37.0", "--replicas=2", "--", "sh",
            "-c", serve,
        ])
        let expose = ["expose", "deployment", "web", "--port=80", "--target-port=8080"]
        _ = try await kube(expose)
        _ = try await kube(expose + ["--name=web-node", "--type=NodePort"])
        _ = try await kube(["rollout", "status", "deployment/web", "--timeout=90s"])

        if dedicatedWorker {
            let boot = ["get", "node", worker, "-o", "jsonpath={.status.nodeInfo.bootID}"]
            let before = try await kube(boot)
            try #require(!before.isEmpty)
            let proxy = [
                "get", "configmap/kube-proxy", "-n", "kube-system", "-o", "jsonpath={.metadata.resourceVersion}",
            ]
            let revision = try await kube(proxy)
            let runtime = ProcessRunner(binary: try executablePath(try #require(env["DOCKAIR_TEST_RUNTIME"])))
            let controlBoot = ["get", "node", native, "-o", "jsonpath={.status.nodeInfo.bootID}"]
            let originalBoot = try await kube(controlBoot)
            try #require(!originalBoot.isEmpty)
            let address = ["get", "node", native, "-o", "jsonpath={.status.addresses[0].address}"]
            let oldAddress = try await kube(address)
            func powerOff(_ node: String, state: String) async throws {
                // Reconfirm ownership of both VMs immediately before each simulated power loss.
                _ = try await run(["kubeconfig", name])
                _ = try? await runtime.run(
                    ["exec", node, "systemctl", "poweroff", "--force", "--force"], timeout: .seconds(10))
                try await eventually(timeout: .seconds(20)) {
                    try await run(["status", name]).contains("State: " + state)
                }
            }
            try await powerOff(worker, state: "degraded")
            let diagnosis = try await cli.run(["k8s", "doctor", name])
            #expect(diagnosis.code != 0)
            #expect(String(decoding: diagnosis.stderr, as: UTF8.self).contains("degraded"))
            #expect(try await run(["status", name]).contains("State: degraded"))
            #expect(try await kube(["get", "--raw=/readyz"]) == "ok")
            if wholeCluster {
                try await powerOff(native, state: "stopped")
                // Interrupt the API wait between VM boots. A new process must resume using the receipt.
                let interrupted = try Command(binary, ["k8s", "start", name], environment)
                try await eventually(timeout: .seconds(30)) {
                    try await run(["status", name]).contains("State: degraded")
                }
                interrupted.process.interrupt()
                #expect(try await interrupted.exit(.seconds(20)) == 130)
            }
            // The first pod after start must reach a Service by name without a retry or a second start.
            let probe = [
                "run", "worker-client", "--image=docker.io/library/busybox:1.37.0", "--restart=Never",
                "--image-pull-policy=Never", "--command", "--", "wget", "-qO-", "-T", "10", "http://web/pod",
            ]
            if wholeCluster {
                #expect(try await run(["start", name]) == "Started \(name)")
            } else {
                let repaired = try await run(["doctor", name, "--repair"])
                #expect(repaired.contains("Worker registration, routes and Service proxy: ready"))
            }
            _ = try await kube(probe)
            let after = try await kube(boot)
            try #require(!after.isEmpty && after != before)
            _ = try await kube([
                "wait", "--for=jsonpath={.status.phase}=Succeeded", "pod/worker-client", "--timeout=60s",
            ])
            #expect(try await kube(["logs", "worker-client"]).hasPrefix("web-"))
            #expect(try await run(["doctor", name]).contains("cluster DNS: ready"))
            #expect(try await run(["start", name]) == "\(name) is already running")
            let currentBoot = try await kube(controlBoot)
            #expect(!currentBoot.isEmpty && (currentBoot != originalBoot) == wholeCluster)
            let changedAddress = try await kube(address) != oldAddress
            #expect((try await kube(proxy) != revision) == changedAddress)
            if wholeCluster { print("Control-plane address changed:", changedAddress) }
        }

        if env["DOCKAIR_TEST_INGRESS"] == "1" {
            try await verifyIngress(binary: binary, name: name, environment: environment, kube: kube)
        }

        let node = try await forward("web-node")
        #expect(try await fetch(node.port).hasPrefix("web-"))
        #expect(try await kube(twins).isEmpty)
        let cluster = try await forward("web")
        #expect(try await fetch(cluster.port).hasPrefix("web-"))
        // `kubectl port-forward` stays on one pod and ends with it.
        let old = try await fetch(cluster.port)
        _ = try await kube(["delete", "pods", "--selector=app=web", "--grace-period=1"])
        _ = try await kube(["rollout", "status", "deployment/web", "--timeout=90s"])
        let replaced = try await fetch(cluster.port)
        #expect(replaced.hasPrefix("web-") && replaced != old)

        node.command.process.interrupt()
        #expect(try await node.command.exit(.seconds(20)) == 0)
        await #expect(throws: CommandError.self) { try await fetch(node.port) }
        // A killed process leaves its Service; the next forward removes it.
        let killed = try await forward("web")
        kill(killed.command.process.processIdentifier, SIGKILL)
        _ = try await killed.command.exit(.seconds(5))
        #expect(try await kube(twins).split(separator: "\n").count == 2)
        let last = try await forward("web")
        #expect(try await kube(twins).split(separator: "\n").count == 2)
        #expect(try await run(["status", name]).components(separatedBy: "Forward: ").count == 3)

        // The same name can carry a new build. Two unrelated Alpine-based images stand in for the builds.
        for (build, expected) in [("alpine:3.22", "none"), (pinnedBuilderImage, "/usr/bin/buildkitd")] {
            try await images.tag(build, target: local)
            #expect(try await run(["load", name, local, local]) == "Loaded \(local) into \(name)")
            let pod = ["run", "local", "--image=" + local, "--restart=Never", "--image-pull-policy=Never"]
            _ = try await kube(pod + ["--command", "--", "sh", "-c", "command -v buildkitd || echo none"])
            _ = try await kube(["wait", "--for=jsonpath={.status.phase}=Succeeded", "pod/local", "--timeout=60s"])
            #expect(try await kube(["logs", "local"]) == expected + "\n")
            if dedicatedWorker {
                let placement = try await kube(["get", "pod/local", "-o", "jsonpath={.spec.nodeName}"])
                #expect(placement == worker)
            }
            _ = try await kube(["delete", "pod", "local"])
        }

        _ = try await run(["delete", name])
        for open in [cluster, last] {
            #expect(try await open.command.exit(.seconds(5)) == 0)
            await #expect(throws: CommandError.self) { try await fetch(open.port) }
        }
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(try await !run(["list"]).contains(name))
        #expect(try Data(contentsOf: untouched) == marker)
        try await images.untagImage(local)
    } catch {
        try? await images.untagImage(local)
        // Never fall back to native deletion by name. Leave the private receipt for recovery if needed.
        let result = try? await cli.run(["k8s", "delete", name], timeout: .seconds(180))
        if result?.code != 0 {
            Issue.record("Inspect dockair k8s status \(name) --data-dir \(directory) before cleanup")
            throw error
        }
        try? FileManager.default.removeItem(atPath: directory)
        throw error
    }
    try FileManager.default.removeItem(atPath: directory)
}

/// Optional HTTP routing on the lifecycle test's private node. Neither this
/// controller nor a cloud load balancer is part of cluster creation.
private func verifyIngress(
    binary: String, name: String, environment: [String: String],
    kube: ([String]) async throws -> String
) async throws {
    let ns = "dockair-ingress"
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("examples/kubernetes/ingress")
    for file in ["controller.yaml", "demo.yaml"] {
        _ = try await kube(["create", "-f", root.appendingPathComponent(file).path])
    }
    for deployment in ["traefik", "demo"] {
        _ = try await kube(["-n", ns, "rollout", "status", "deployment/" + deployment, "--timeout=90s"])
    }
    let service = ["-n", ns, "get", "service/traefik", "-o"]
    let nodePort = service + ["jsonpath={.spec.ports[0].nodePort}"]
    let companions = ["-n", ns, "get", "services", "-l", "app.kubernetes.io/managed-by=dockair", "-o", "name"]
    try #require(try await kube(service + ["jsonpath={.spec.type}"]) == "LoadBalancer")
    try #require(try await kube(service + ["jsonpath={.status.loadBalancer.ingress}"]).isEmpty)
    try #require(try await !kube(nodePort).isEmpty)

    func checkRoutes(temporary: Bool) async throws {
        let command = try Command(binary, ["k8s", "forward", name, "traefik", ":80", "-n", ns], environment)
        defer { if command.process.isRunning { command.process.interrupt() } }
        let port = try await command.port()
        let curl = ProcessRunner(binary: "/usr/bin/curl")
        func fetch(_ path: String, host: String = "demo.test") async throws -> String {
            let args = [
                "-q", "--noproxy", "*", "--silent", "--show-error", "--max-time", "5", "-H", "Host: " + host,
                "-w", "%{http_code}", "http://127.0.0.1:\(port)" + path,
            ]
            return String(decoding: try await curl.checked(args), as: UTF8.self)
        }
        if !temporary {
            // Readiness of the proxy does not imply it has observed the new Ingress yet.
            try await eventually {
                try await Task.sleep(for: .milliseconds(250))
                return (try? await fetch("/")) == "site\n200"
            }
        }
        // On the temporary NodePort, check the very first request without a client retry.
        #expect(try await fetch("/api/version") == "v1\n200")
        #expect(try await fetch("/") == "site\n200")
        #expect(try await fetch("/", host: "other.test").hasSuffix("404"))
        let count = try await kube(companions).split(separator: "\n").count
        #expect(count == (temporary ? 1 : 0))
        if temporary {
            _ = try await kube(["-n", ns, "delete", "ingress/demo"])
            try await eventually {
                try await Task.sleep(for: .milliseconds(250))
                return try await fetch("/api/version").hasSuffix("404")
            }
        }
        command.process.interrupt()
        #expect(try await command.exit(.seconds(20)) == 0)
        #expect(try await kube(companions).isEmpty)
    }

    try await checkRoutes(temporary: false)
    // Disabling allocation alone does not remove an already assigned node port.
    let patch = """
        [{"op":"add","path":"/spec/allocateLoadBalancerNodePorts","value":false},
         {"op":"remove","path":"/spec/ports/0/nodePort"}]
        """
    _ = try await kube(["-n", ns, "patch", "service/traefik", "--type=json", "-p", patch])
    try #require(try await kube(nodePort).isEmpty)
    try await checkRoutes(temporary: true)
    #expect(try await kube(nodePort).isEmpty)
}

/// Pod status and EndpointSlices can both describe the previous boot briefly.
private func readyReader(
    _ worker: String, marker: String, previousContainer: String = "",
    kube: ([String]) async throws -> String
) async throws -> (name: String, uid: String, container: String) {
    let pods = ["get", "pods", "-l", "app.kubernetes.io/instance=reader", "-o", "json"]
    let endpoints = ["get", "endpointslices", "-l", "kubernetes.io/service-name=reader", "-o", "json"]
    let deadline = ContinuousClock.now + .seconds(60)
    repeat {
        let list = try JSON.decode(Data(try await kube(pods).utf8))["items"].array
        if list.count == 1, let pod = list.first, pod["metadata"]["deletionTimestamp"] == .null,
            let status = pod["status"]["containerStatuses"].array.first, status["ready"].bool
        {
            let container = status["containerID"].string
            let uid = pod["metadata"]["uid"].string
            let name = pod["metadata"]["name"].string
            try #require(pod["spec"]["nodeName"].string == worker)
            let slices = try JSON.decode(Data(try await kube(endpoints).utf8))["items"].array
            let ready = slices.flatMap { $0["endpoints"].array }.filter { $0["conditions"]["ready"].bool }
            if !container.isEmpty, container != previousContainer, !uid.isEmpty,
                ready.map({ $0["targetRef"]["uid"].string }) == [uid]
            {
                let contents = try await kube(["exec", name, "--", "cat", "/data/marker"])
                try #require(contents == marker + "\n")
                return (name, uid, container)
            }
        }
        try await Task.sleep(for: .milliseconds(500))
    } while ContinuousClock.now < deadline
    throw APIError(504, "reader did not get a fresh, ready container and matching Service endpoint on the worker")
}

/// Opt-in Helm client check against the same private cluster and claim. Never
/// inherit the active context, plugins, or a user's Helm release storage driver.
private func verifyVolumeChart(
    binary: String, directory: String, config: String, chart: String, marker: String,
    kube: ([String]) async throws -> String, worker: String?, recover: () async throws -> Void
) async throws {
    let environment: [String: String] = [
        "HOME": directory, "KUBECONFIG": config, "HELM_CACHE_HOME": directory + "/cache/helm",
        "HELM_CONFIG_HOME": directory + "/helm-config", "HELM_DATA_HOME": directory + "/helm-data",
        "HELM_PLUGINS": directory + "/plugins",
    ]
    let runner = ProcessRunner(binary: try executablePath(binary), environment: environment)
    func helm(_ args: [String]) async throws {
        let flags = ["--kubeconfig", config, "--namespace", "default", "--wait", "--timeout", "90s"]
        _ = try await runner.checked(args + flags, timeout: .seconds(120))
    }
    func check(_ prefix: String, stage: String) async throws {
        do {
            _ = try await kube(["rollout", "status", "deployment/reader", "--timeout=60s"])
            let fetch = ["wget", "-qO-", "-T", "10", "http://reader/"]
            let response = try await kube(["exec", "deployment/reader", "--"] + fetch)
            #expect(response == "\(prefix) \(marker)\n")
        } catch {
            Issue.record("Helm reader rollout or Service request failed after \(stage)")
            throw error
        }
    }
    try await helm(["install", "reader", chart])
    try await check("first", stage: "install")
    if let worker {
        let deployment = ["get", "deployment/reader", "-o", "jsonpath={.metadata.uid}"]
        let uid = try await kube(deployment)
        try #require(!uid.isEmpty)
        let original = try await readyReader(worker, marker: marker, kube: kube)
        try await recover()
        try #require(try await kube(deployment) == uid)
        let restored = try await readyReader(worker, marker: marker, previousContainer: original.container, kube: kube)
        try await check("first", stage: "two-node recovery")

        // The chart copies the marker into an emptyDir at startup. Require a new Pod and
        // a new Service endpoint, so a surviving HTTP document cannot satisfy the check.
        _ = try await kube(["delete", "pod/" + restored.name, "--grace-period=1", "--timeout=45s"])
        let replacement = try await readyReader(
            worker, marker: marker, previousContainer: restored.container, kube: kube)
        try #require(replacement.uid != restored.uid)
        try await check("first", stage: "pod replacement")
    }
    try await helm(["upgrade", "reader", chart, "--set-string", "prefix=second"])
    try await check("second", stage: "upgrade")
    try await helm(["rollback", "reader", "1"])
    try await check("first", stage: "rollback")
    try await helm(["uninstall", "reader"])
    let objects = ["get", "deployment/reader", "service/reader", "--ignore-not-found", "-o", "name"]
    #expect(try await kube(objects).isEmpty)
}

/// A reboot powers the node off without a shutdown, and the next boot gives it another address.
@Test(.enabled(if: enabled))
func nativeKubernetesStartAfterPowerLoss() async throws {
    try await verifyNodeRecovery(dynamicStorage: false)
}

/// Opt in separately: the external controller can manage PVs across this private cluster.
@Test(.enabled(if: enabled && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DYNAMIC_STORAGE"] == "1"))
func nativeKubernetesDynamicStorage() async throws {
    try await verifyNodeRecovery(dynamicStorage: true)
}

/// Separate opt-in: installs the controller and a Helm workload, then powers off both private VMs.
@Test(.enabled(if: enabled && ProcessInfo.processInfo.environment["DOCKAIR_TEST_K8S_STORAGE"] == "1"))
func nativeKubernetesTwoNodeStorage() async throws {
    try await verifyNodeRecovery(dynamicStorage: true, dedicatedWorker: true)
}

private func verifyNodeRecovery(dynamicStorage: Bool, dedicatedWorker: Bool = false) async throws {
    let env = ProcessInfo.processInfo.environment
    let helm = env["DOCKAIR_TEST_HELM"]
    if dedicatedWorker { _ = try executablePath(try #require(helm)) }
    let binary = dockairBinary()
    let kubectl = try executablePath(env["DOCKAIR_TEST_KUBECTL"] ?? "kubectl")
    let runtime = ProcessRunner(binary: try executablePath(try #require(env["DOCKAIR_TEST_RUNTIME"])))
    let directory = try temporaryDirectory()
    var environment = env.filter { ["PATH", "HOME", "USER", "TMPDIR"].contains($0.key) }
    environment["DOCKAIR_HOME"] = directory
    environment["DOCKAIR_CONTAINER"] = env["DOCKAIR_TEST_RUNTIME"]
    let cli = ProcessRunner(binary: binary, environment: environment)
    let client = ProcessRunner(binary: kubectl, environment: environment)
    let name = "test-" + String(newID().prefix(10))

    func run(_ args: [String]) async throws -> String {
        let output = try await cli.checked(["k8s"] + args, timeout: .seconds(800))
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    do {
        var create = ["create", "--name", name]
        if dedicatedWorker { create += ["--workers", "1"] }
        _ = try await run(create)
        let path = try await run(["kubeconfig", name])
        let status = try await run(["status", name]).split(separator: "\n")
        let line = try #require(status.first { $0.hasPrefix("Native name: ") })
        let native = String(line.dropFirst("Native name: ".count))
        let worker = dedicatedWorker ? native + "-worker-1" : nil
        if let worker { try #require(status.contains(Substring("Worker: " + worker))) }
        func kube(_ args: [String]) async throws -> String {
            let options = ["--kubeconfig=" + path, "--cache-dir=" + directory + "/cache", "--request-timeout=15s"]
            return String(decoding: try await client.checked(options + args, timeout: .seconds(120)), as: UTF8.self)
        }
        let address = ["get", "nodes", "--output=jsonpath={.items[0].status.addresses[0].address}"]
        let serve = "echo served > /tmp/answer; exec httpd -f -p 8080 -h /tmp"
        _ = try await kube([
            "create", "deployment", "web", "--image=docker.io/library/busybox:1.37.0", "--", "sh", "-c", serve,
        ])
        _ = try await kube(["expose", "deployment", "web", "--port=80", "--target-port=8080"])
        _ = try await kube(["rollout", "status", "deployment/web", "--timeout=90s"])
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let examples = root.appendingPathComponent("examples/kubernetes")
        let volume = examples.appendingPathComponent(dynamicStorage ? "dynamic/claim.yaml" : "volume.yaml").path
        let clientPod = examples.appendingPathComponent("client.yaml").path
        if dynamicStorage {
            _ = try await kube(["create", "-f", examples.appendingPathComponent("dynamic/provisioner.yaml").path])
            _ = try await kube([
                "-n", "dockair-storage", "rollout", "status", "deployment/provisioner", "--timeout=90s",
            ])
        }
        _ = try await kube(["create", "-f", volume])
        let claim = ["get", "pvc/dockair-data", "-o", "jsonpath={.metadata.uid}"]
        let boundVolume = ["get", "pvc/dockair-data", "-o", "jsonpath={.spec.volumeName}"]
        let claimID = try await kube(claim)
        try #require(!claimID.isEmpty)
        if dynamicStorage {
            // WaitForFirstConsumer: no PV exists until the scheduler places the pod.
            try #require(try await kube(boundVolume).isEmpty)
            try #require(try await kube(["get", "pv", "-o", "name"]).isEmpty)
        }
        func mountData() async throws {
            _ = try await kube(["create", "-f", clientPod])
            _ = try await kube(["wait", "--for=condition=Ready", "pod/storage-client", "--timeout=60s"])
            if let worker {
                let node = try await kube(["get", "pod/storage-client", "-o", "jsonpath={.spec.nodeName}"])
                try #require(node == worker)
            }
        }
        func unmountData() async throws {
            _ = try await kube(["delete", "pod/storage-client", "--grace-period=1", "--timeout=45s"])
        }
        try await mountData()
        let pv = try await kube(boundVolume)
        try #require(!pv.isEmpty)
        let volumeUID = ["get", "pv/" + pv, "-o", "jsonpath={.metadata.uid}"]
        let originalPV = try await kube(volumeUID)
        try #require(!originalPV.isEmpty)
        func readData() async throws {
            try await mountData()
            try #require(try await kube(claim) == claimID)
            try #require(try await kube(boundVolume) == pv)
            try #require(try await kube(volumeUID) == originalPV)
            #expect(try await kube(["exec", "storage-client", "--", "cat", "/data/marker"]) == name + "\n")
            try await unmountData()
        }
        _ = try await kube(["exec", "storage-client", "--", "sh", "-c", "echo \(name) > /data/marker && sync"])
        try await unmountData()
        // No pod can recreate the marker: the same claim has to supply it.
        try await readData()

        let before = try await kube(address)
        _ = try await kube(["create", "configmap", "last", "--from-literal=value=written-before-power-loss"])

        func cutPower() async throws {
            func stop(_ node: String, state: String) async throws {
                try #require(try await run(["kubeconfig", name]) == path)
                _ = try? await runtime.run(
                    ["exec", node, "systemctl", "poweroff", "--force", "--force"], timeout: .seconds(10))
                try await eventually(timeout: .seconds(20)) {
                    try await run(["status", name]).contains("State: " + state)
                }
            }
            if let worker { try await stop(worker, state: "degraded") }
            try await stop(native, state: "stopped")
        }
        // A new pod reaches the Service by name, which needs both cluster DNS and kube-proxy.
        func reachService(from pod: String) async throws {
            let image = "--image=docker.io/library/busybox:1.37.0"
            let fetch = ["wget", "-qO-", "-T", "10", "http://web/answer"]
            _ = try await kube(["run", pod, image, "--restart=Never", "--command", "--"] + fetch)
            _ = try await kube(["wait", "--for=jsonpath={.status.phase}=Succeeded", "pod/" + pod, "--timeout=60s"])
            #expect(try await kube(["logs", pod]) == "served\n")
        }

        if worker == nil {
            // The second start finds the node running and must still finish the repair and the checks.
            try await cutPower()
            let interrupted = try Command(binary, ["k8s", "start", name], environment)
            try await eventually(timeout: .seconds(30)) { try await run(["status", name]).contains("State: running") }
            interrupted.process.interrupt()
            #expect(try await interrupted.exit(.seconds(10)) == 130)
            #expect(try await run(["start", name]) == "\(name) is already running")
            #expect(try await run(["kubeconfig", name]) == path)
            let after = try await kube(address)
            #expect(after != before, "the node kept its address, so this run did not test the repair")
            let saved = try await kube(["get", "configmap", "last", "--output=jsonpath={.data.value}"])
            #expect(saved == "written-before-power-loss")
            try await reachService(from: "first")
            try await readData()
        }
        func recover() async throws {
            let boots = ["get", "nodes", "-o", "jsonpath={.items[*].status.nodeInfo.bootID}"]
            let old = Set(try await kube(boots).split(separator: " "))
            try #require(old.count == (dedicatedWorker ? 2 : 1))
            try await cutPower()
            #expect(try await run(["start", name]) == "Started \(name)")
            try #require(try await run(["kubeconfig", name]) == path)
            let current = Set(try await kube(boots).split(separator: " "))
            try #require(current.count == old.count && current.isDisjoint(with: old))
            let saved = try await kube(["get", "configmap", "last", "--output=jsonpath={.data.value}"])
            #expect(saved == "written-before-power-loss")
            try await reachService(from: "second")
            try await readData()
        }
        if worker == nil { try await recover() }
        if let helm {
            try await verifyVolumeChart(
                binary: helm, directory: directory, config: path,
                chart: examples.appendingPathComponent("volume-reader").path, marker: name, kube: kube,
                worker: worker, recover: recover)
            // Helm owns the reader, not the claim or its contents.
            try await readData()
        }
        if dynamicStorage {
            let resource = "pv/" + pv
            let object = try await kube(["get", resource, "-o", "json"])
            let provisioned = try JSON.decode(Data(object.utf8))
            try #require(provisioned["spec"]["claimRef"]["uid"].string == claimID)
            try #require(provisioned["spec"]["storageClassName"].string == "dockair-local")
            try #require(provisioned["spec"]["persistentVolumeReclaimPolicy"].string == "Delete")
            let data = "/var/lib/dockair/dynamic/pvc-\(claimID)_default_dockair-data"
            try #require(provisioned["spec"]["hostPath"]["path"].string == data)
            // A deleted PV object alone does not prove reclamation on the node.
            if let worker {
                let affinity = provisioned["spec"]["nodeAffinity"]["required"]["nodeSelectorTerms"].array
                let terms = try #require(affinity.first)["matchExpressions"].array
                try #require(affinity.count == 1)
                let pinned = terms.contains {
                    $0["key"] == "kubernetes.io/hostname" && $0["operator"] == "In"
                        && $0["values"].strings == [worker]
                }
                try #require(pinned)
                _ = try await runtime.checked(["exec", native, "test", "!", "-e", data])
            }
            let probe = ["exec", worker ?? native, "test"]
            _ = try await runtime.checked(probe + ["-f", data + "/marker"])
            _ = try await kube(["delete", "pvc/dockair-data", "--timeout=60s"])
            _ = try await kube(["wait", "--for=delete", resource, "--timeout=60s"])
            _ = try await runtime.checked(probe + ["!", "-e", data])

            // The controller must also provision a fresh claim after the reboot.
            _ = try await kube(["create", "-f", volume])
            try await mountData()
            #expect(try await kube(claim) != claimID)
            #expect(try await kube(boundVolume) != pv)
            _ = try await kube(["exec", "storage-client", "--", "test", "!", "-e", "/data/marker"])
            try await unmountData()
        }
        _ = try await run(["delete", name])
    } catch {
        // Never fall back to native deletion by name. Leave the private receipt for recovery if needed.
        let result = try? await cli.run(["k8s", "delete", name], timeout: .seconds(180))
        if result?.code != 0 {
            Issue.record("Inspect dockair k8s status \(name) --data-dir \(directory) before cleanup")
            throw error
        }
        try? FileManager.default.removeItem(atPath: directory)
        throw error
    }
    try FileManager.default.removeItem(atPath: directory)
}

/// Ctrl-C must not strand a VM that DockAir then refuses to delete.
@Test(.enabled(if: enabled))
func nativeKubernetesInterruptedCreate() async throws {
    let env = ProcessInfo.processInfo.environment
    let directory = try temporaryDirectory()
    var environment = env.filter { ["PATH", "HOME", "USER", "TMPDIR"].contains($0.key) }
    environment["DOCKAIR_HOME"] = directory
    environment["DOCKAIR_CONTAINER"] = env["DOCKAIR_TEST_RUNTIME"]
    let cli = ProcessRunner(binary: dockairBinary(), environment: environment)
    let create = try Command(dockairBinary(), ["k8s", "create", "--name", "stopped"], environment)
    func listed() async throws -> String { String(decoding: try await cli.checked(["k8s", "list"]), as: UTF8.self) }
    // Interrupt once the node VM exists. The list also shows that reads work during a create.
    try await eventually(timeout: .seconds(300)) { try await listed().contains("stopped\tunconfirmed\t") }
    let native = try #require(try await listed().firstMatch(of: /dockair-k8s-[0-9a-f-]+/)).output
    create.process.interrupt()
    #expect(try await create.exit(.seconds(400)) != 0)
    #expect(try await !listed().contains("stopped"))
    let runtime = ProcessRunner(binary: try executablePath(try #require(env["DOCKAIR_TEST_RUNTIME"])))
    let clusters = String(decoding: try await runtime.checked(["cluster", "list"]), as: UTF8.self)
    #expect(!clusters.contains(native))
    try FileManager.default.removeItem(atPath: directory)
}
