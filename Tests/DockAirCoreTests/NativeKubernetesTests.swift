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
            #expect(try await run(["start", name]) == "Started \(name)")
            _ = try await kube(probe)
            let after = try await kube(boot)
            try #require(!after.isEmpty && after != before)
            _ = try await kube([
                "wait", "--for=jsonpath={.status.phase}=Succeeded", "pod/worker-client", "--timeout=60s",
            ])
            #expect(try await kube(["logs", "worker-client"]).hasPrefix("web-"))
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

/// Opt-in Helm client check against the same private node and claim. Never
/// inherit the active context, plugins, or a user's Helm release storage driver.
private func verifyVolumeChart(
    binary: String, directory: String, config: String, chart: String, marker: String,
    kube: ([String]) async throws -> String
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
    func check(_ prefix: String) async throws {
        _ = try await kube(["rollout", "status", "deployment/reader", "--timeout=60s"])
        let fetch = ["wget", "-qO-", "-T", "10", "http://reader/"]
        let response = try await kube(["exec", "deployment/reader", "--"] + fetch)
        #expect(response == "\(prefix) \(marker)\n")
    }
    try await helm(["install", "reader", chart])
    try await check("first")
    try await helm(["upgrade", "reader", chart, "--set-string", "prefix=second"])
    try await check("second")
    try await helm(["rollback", "reader", "1"])
    try await check("first")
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

private func verifyNodeRecovery(dynamicStorage: Bool) async throws {
    let env = ProcessInfo.processInfo.environment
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
        _ = try await run(["create", "--name", name])
        let path = try await run(["kubeconfig", name])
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
        }
        func unmountData() async throws {
            _ = try await kube(["delete", "pod/storage-client", "--grace-period=1", "--timeout=45s"])
        }
        try await mountData()
        let pv = try await kube(boundVolume)
        try #require(!pv.isEmpty)
        func readData() async throws {
            try await mountData()
            #expect(try await kube(claim) == claimID)
            #expect(try await kube(boundVolume) == pv)
            #expect(try await kube(["exec", "storage-client", "--", "cat", "/data/marker"]) == name + "\n")
            try await unmountData()
        }
        _ = try await kube(["exec", "storage-client", "--", "sh", "-c", "echo \(name) > /data/marker && sync"])
        try await unmountData()
        // No pod can recreate the marker: the same claim has to supply it.
        try await readData()

        let before = try await kube(address)
        _ = try await kube(["create", "configmap", "last", "--from-literal=value=written-before-power-loss"])

        let status = try await run(["status", name]).split(separator: "\n")
        let native = try #require(status.first { $0.hasPrefix("Native name: ") }).dropFirst("Native name: ".count)
        func cutPower() async throws {
            // The node ends before this command can report a result.
            _ = try? await runtime.run(
                ["exec", String(native), "systemctl", "poweroff", "--force", "--force"], timeout: .seconds(10))
            try await eventually(timeout: .seconds(20)) { try await run(["status", name]).contains("State: stopped") }
        }
        // A new pod reaches the Service by name, which needs both cluster DNS and kube-proxy.
        func reachService(from pod: String) async throws {
            let image = "--image=docker.io/library/busybox:1.37.0"
            let fetch = ["wget", "-qO-", "-T", "10", "http://web/answer"]
            _ = try await kube(["run", pod, image, "--restart=Never", "--command", "--"] + fetch)
            _ = try await kube(["wait", "--for=jsonpath={.status.phase}=Succeeded", "pod/" + pod, "--timeout=60s"])
            #expect(try await kube(["logs", pod]) == "served\n")
        }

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
        #expect(try await kube(["get", "configmap", "last", "--output=jsonpath={.data.value}"]).hasPrefix("written"))
        try await reachService(from: "first")
        try await readData()

        // The repair lasts.
        try await cutPower()
        #expect(try await run(["start", name]) == "Started \(name)")
        try await reachService(from: "second")
        try await readData()
        if let helm = env["DOCKAIR_TEST_HELM"] {
            try await verifyVolumeChart(
                binary: helm, directory: directory, config: path,
                chart: examples.appendingPathComponent("volume-reader").path, marker: name, kube: kube)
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
            let probe = ["exec", String(native), "test"]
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
