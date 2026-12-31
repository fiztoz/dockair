import Darwin
import Foundation
import Testing

@testable import DockAirCore

actor ClusterFixture {
    typealias Inventory = KubernetesRuntime.Inventory
    var live = Inventory(root: "/test/runtime")
    var calls: [[String]] = []
    var lastConfig = ""
    var id = ""
    enum Fault { case none, create, noConfig, delete, orphan, offline, cli, start, workerUpdate, sync }
    var fault = Fault.none
    /// When set, the first inventory after a successful create or start fails once.
    var outageAfterCreate = false
    var outageAfterStart = false
    var starts: [String] = []
    nonisolated let workerBoot = UUID()
    var reportedBoot = UUID()
    var freshProxy = false
    var synced: [String] = []
    func sync(_ node: String) throws {
        #expect(live.nodes[node] != nil)
        if fault == .sync { throw APIError(502, "sync failed") }
        synced.append(node)
    }
    var endpointChanges: [[String]] = []
    var nextControlIP: String?
    func changeControlIP(_ value: String) { nextControlIP = value }
    func updateWorker(_ node: String, _ allowed: [String], _ new: String) throws {
        #expect(node == id + "-worker-1")
        #expect(allowed.contains(new))
        endpointChanges.append(allowed)
        if fault == .workerUpdate { throw APIError(502, "kubelet update failed") }
    }
    var workerRoutes: [JSON] = []
    var controlRoutes: [JSON] = []
    func setRoutes(worker: [JSON], control: [JSON]) {
        workerRoutes = worker
        controlRoutes = control
    }
    func routes(_ node: String) -> [JSON] { node == id ? controlRoutes : workerRoutes }
    func reportWorkerBoot(freshProxy: Bool = false) {
        reportedBoot = workerBoot
        self.freshProxy = freshProxy
    }
    /// Readiness checks that fail after a start. The node stops at `diesAfter` of them.
    var unreadyChecks = 0
    var diesAfter = Int.max
    /// kube-proxy's stored configuration, or nil for a cluster without kube-proxy.
    var proxyConfig: String?
    /// What the running kube-proxy read when it started. Cluster DNS needs the loopback address there.
    var proxyRunsWith: String?
    var proxyAnnotation: String?
    var proxyRestarts = 0
    /// Restarts that fail before one succeeds.
    var failedRestarts = 0
    /// Successive answers to the cluster DNS query. The last one repeats.
    var dnsPods: [JSON] = []
    var dnsQueries = 0
    /// Holds a create open, as Apple's CLI does for about a minute.
    var gate: AsyncStream<Void>?
    /// Services by namespace/name. Kubernetes assigns `backend` as the node port of a new one.
    var services: [String: JSON] = [:]
    var backend = 0
    var kubectlCalls: [[String]] = []
    /// Holds the removal of a Service open.
    var removalGate: AsyncStream<Void>?
    var manifests: [JSON] = []
    /// Local images by name, and what the node reports after an import.
    var local: [String: KubernetesRuntime.Image] = [:]
    var node: [String: String] = [:]
    var imports: [Data] = []
    var importNodes: [String] = []
    var checkedNodes: [String] = []
    /// Lookups that still miss a new image, as containerd announces it asynchronously.
    var announceAfter = 0

    nonisolated func client(_ path: String) -> Kubernetes {
        let runtime = KubernetesRuntime(
            inventory: { try await self.inventory() },
            invoke: { args, config, root in try await self.invoke(args, config, root) },
            checkCLI: { root in try await self.checkCLI(root) },
            start: { id in try await self.start(id) },
            bootID: { _, _ in self.workerBoot },
            sync: { id, _ in try await self.sync(id) },
            updateWorker: { id, _, old, new in try await self.updateWorker(id, old, new) },
            routes: { id, _ in await self.routes(id) },
            kubectl: { args, input, id, root in try await self.kubectl(args, input, id, root) },
            exportImages: { names, archive in try await self.export(names, archive) },
            importImages: { archive, id, root in try await self.load(archive, id, root) },
            imageID: { reference, id, root in try await self.imageID(reference, id, root) })
        var client = Kubernetes(directory: path, runtime: runtime)
        client.readyTimeout = .seconds(30)
        return client
    }

    func fail(_ fault: Fault) { self.fault = fault }
    func failAfterCreate() { outageAfterCreate = true }
    func failAfterStart() { outageAfterStart = true }
    func failRestarts(_ count: Int) { failedRestarts = count }
    func replace(_ inventory: Inventory) { live = inventory }
    func setState(_ state: String) {
        guard let old = live.clusters[id] else { return }
        live.clusters[id] = .init(
            created: old.created, version: old.version, state: state, nodes: old.nodes, shared: old.shared)
    }
    func boot(unreadyChecks: Int, diesAfter: Int = .max) {
        self.unreadyChecks = unreadyChecks
        self.diesAfter = diesAfter
    }
    func network(proxyConfig: String?, dnsPods: [JSON]) {
        self.proxyConfig = proxyConfig
        proxyRunsWith = proxyConfig
        self.dnsPods = dnsPods
    }
    func checkCLI(_ root: String) throws {
        #expect(root == live.root)
        if fault == .cli { throw invalid("no matching CLI") }
    }
    func start(_ id: String) throws {
        starts.append(id)
        if fault == .start { throw APIError(502, "port in use") }
        if id == self.id, live.nodes[id + "-worker-1"]?.status == .stopped {
            setState("degraded")
            if let nextControlIP { live.nodes[id]?.address = nextControlIP }
        } else {
            setState("running")
        }
        live.nodes[id]?.status = .running
        live.nodes[id]?.started = nodeBoot
        outageAfterCreate = outageAfterStart
        outageAfterStart = false
    }
    func hold(_ gate: AsyncStream<Void>) { self.gate = gate }
    func holdRemoval(_ gate: AsyncStream<Void>) { removalGate = gate }
    func serve(_ backend: Int, _ services: [String: JSON]) {
        self.backend = backend
        self.services = services
    }

    func stock(_ images: [String: KubernetesRuntime.Image], announceAfter: Int = 0) {
        local = images
        self.announceAfter = announceAfter
    }
    func export(_ names: [String], _ archive: String) throws -> [KubernetesRuntime.Image] {
        try Data(names.joined(separator: " ").utf8).write(to: URL(fileURLWithPath: archive))
        return try names.map { name in
            guard let image = local[name] else { throw missingImage(name) }
            return image
        }
    }
    func load(_ archive: FileHandle, _ id: String, _ root: String) throws {
        #expect(root == live.root)
        guard live.nodes[id] != nil else { throw APIError(502, "no node") }
        var info = stat()
        #expect(
            fstat(archive.fileDescriptor, &info) == 0 && info.st_nlink == 0, "a killed load would leave its archive")
        let data = try #require(try archive.readToEnd())
        imports.append(data)
        importNodes.append(id)
        for name in String(decoding: data, as: UTF8.self).split(separator: " ") {
            if let image = local[String(name)] { node[image.reference] = image.id }
        }
    }
    func imageID(_ reference: String, _ id: String, _ root: String) throws -> String? {
        #expect(root == live.root && live.nodes[id] != nil)
        checkedNodes.append(id)
        announceAfter -= 1
        return announceAfter >= 0 ? nil : node[reference]
    }

    func kubectl(_ args: [String], _ input: Data?, _ id: String, _ root: String) async throws -> Data {
        #expect(root == live.root)
        guard live.nodes[id] != nil else { throw APIError(502, "no node") }
        kubectlCalls.append(args)
        if args.starts(with: ["get", "--raw=/readyz"]) {
            unreadyChecks -= 1
            diesAfter -= 1
            if diesAfter == 0 { setState("stopped") }
            guard unreadyChecks < 0 else { throw APIError(502, "not ready") }
            return Data("ok".utf8)
        }
        if args[1] == "nodes" {
            #expect(args[2] == id && args[3] == id + "-worker-1")
            let status: JSON = [
                "addresses": [["type": "InternalIP", "address": "192.0.2.2"]],
                "conditions": [["type": "Ready", "status": "True"]],
                "nodeInfo": ["bootID": .string(reportedBoot.uuidString)],
            ]
            let control: JSON = ["metadata": ["name": .string(id)], "spec": ["podCIDR": "10.244.0.0/24"]]
            let worker: JSON = [
                "metadata": ["name": .string(id + "-worker-1")], "spec": ["podCIDR": "10.244.1.0/24"], "status": status,
            ]
            let list: JSON = ["items": [worker, control]]
            return try list.data()
        }
        if args.contains("--selector=k8s-app in (kube-proxy,kube-dns)") {
            var proxy = dnsPod(after: freshProxy ? 2 : -60)
            proxy["metadata"]["labels"]["k8s-app"] = "kube-proxy"
            proxy["spec"]["nodeName"] = .string(id + "-worker-1")
            var dns = dnsPod(after: 1)
            dns["metadata"]["labels"]["k8s-app"] = "kube-dns"
            dns["spec"]["nodeName"] = .string(id)
            let list: JSON = ["items": [proxy, dns]]
            return try list.data()
        }
        if args[1] == "configmap" {
            guard let proxyConfig else { throw APIError(404, "not found") }
            if args[0] == "patch" {
                let patch = try JSON.decode(Data(try #require(args.last).dropFirst("--patch=".count).utf8))
                self.proxyConfig = patch["data"]["kubeconfig.conf"].string
                return Data()
            }
            let config: JSON = [
                "metadata": ["resourceVersion": "5"], "data": ["kubeconfig.conf": .string(proxyConfig)],
            ]
            return try config.data()
        }
        if args[1] == "daemonset" {
            #expect(args[0] == "patch" && args[2] == "kube-proxy")
            failedRestarts -= 1
            guard failedRestarts < 0 else { throw APIError(502, "restart failed") }
            let patch = try JSON.decode(Data(try #require(args.last).dropFirst("--patch=".count).utf8))
            let annotation = patch["spec"]["template"]["metadata"]["annotations"]["dockair/api-server"].string
            // Kubernetes replaces the pod only if its template changed.
            if annotation != proxyAnnotation {
                proxyAnnotation = annotation
                proxyRunsWith = proxyConfig
                proxyRestarts += 1
            }
            return Data()
        }
        if args[1] == "pods" {
            #expect(args[0] == "get")
            dnsQueries += 1
            if let proxyRunsWith, !proxyRunsWith.contains("https://127.0.0.1:6443") {
                let broken: JSON = ["items": [dnsPod(ready: "False", after: 10)]]
                return try broken.data()
            }
            let list: JSON = ["items": .array(dnsPods.first.map { [$0] } ?? [])]
            if dnsPods.count > 1 { dnsPods.removeFirst() }
            return try list.data()
        }
        if args[0] == "create" {
            var service = try JSON.decode(try #require(input))
            manifests.append(service)
            service["spec"]["ports"] = [["port": 80, "nodePort": .integer(Int64(backend))]]
            services[service["metadata"]["namespace"].string + "/" + service["metadata"]["name"].string] = service
            return try service.data()
        }
        let key = args[3].dropFirst("--namespace=".count) + "/" + args[2]
        if args[0] == "delete" {
            if let removalGate { for await _ in removalGate {} }
            services[key] = nil
            return Data()
        }
        guard let service = services[key] else { throw APIError(404, "not found") }
        return try service.data()
    }

    func inventory() throws -> Inventory {
        if fault == .offline { throw APIError(502, "service unavailable") }
        if outageAfterCreate, live.clusters[id] != nil {
            outageAfterCreate = false
            throw APIError(502, "transient")
        }
        return live
    }

    func invoke(_ args: [String], _ path: String, _ root: String) async throws {
        #expect(root == live.root)
        #expect(!FileManager.default.fileExists(atPath: path))
        calls.append(args)
        let name = args[2]
        if args[0] == "create" {
            id = name
            lastConfig = path
            if let gate { for await _ in gate {} }
            #expect(!Task.isCancelled)
            let created = Date(timeIntervalSinceReferenceDate: 1234.125)
            var nodes = [name]
            if args.contains("--workers") {
                let worker = name + "-worker-1"
                nodes.append(worker)
                live.nodes[worker] = .init(
                    created: created.addingTimeInterval(2), isCluster: true, address: "192.0.2.2",
                    started: nodeBoot, role: "worker")
            }
            live.clusters[name] = .init(
                created: created, version: "v1.35.5", state: "running", nodes: nodes, shared: false)
            live.nodes[name] = .init(
                created: created.addingTimeInterval(1), isCluster: true, address: "127.0.0.1", started: nodeBoot,
                role: nodes.count == 1 ? "control-plane,worker" : "control-plane")
            if fault == .create { throw APIError(502, "ambiguous create") }
            if fault != .noConfig {
                let data = Data("private fixture data".utf8)
                try data.write(to: URL(fileURLWithPath: path))
                #expect(chmod(path, 0o600) == 0)
            }
        } else {
            #expect(args == ["delete", "--name", id])
            if fault == .delete { throw APIError(502, "failed delete") }
            live.clusters[name] = nil
            if fault != .orphan {
                live.nodes[name] = nil
                live.nodes[name + "-worker-1"] = nil
            }
        }
    }
}

let createDev = Kubernetes.Action.create("dev", cpus: 2, memory: "3g")

private let nodeBoot = Date(timeIntervalSinceReferenceDate: 9000)

/// A cluster DNS pod whose container started this many seconds after the node's current boot.
private func dnsPod(ready: String = "True", after seconds: Double) -> JSON {
    let running: JSON = ["running": ["startedAt": .string((nodeBoot + seconds).formatted(.iso8601))]]
    let conditions: JSON = [["type": "Ready", "status": .string(ready)]]
    return ["status": ["conditions": conditions, "containerStatuses": [["state": running]]]]
}

private func proxyConfig(_ address: String) -> String {
    "clusters:\n- cluster:\n    server: https://\(address):6443\n  name: default\n"
}

@Test func kubernetesDashboardRepairsOnlyAfterExplicitRequest() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    var client = fixture.client(root)
    client.readyTimeout = .zero
    _ = try await client.run(createDev)
    await fixture.setState("stopped")
    let clusters = try await client.dashboardClusters()
    let cluster = try #require(clusters.first)
    await #expect(throws: APIError.self) { try await client.dashboardDoctor(cluster) }
    #expect(await fixture.starts.isEmpty)
    await fixture.network(proxyConfig: proxyConfig("192.0.2.7"), dnsPods: [dnsPod(after: 1)])
    let report = try await client.dashboardDoctor(cluster, repair: true)
    #expect(report.contains("cluster DNS: ready"))
    #expect(await fixture.starts == [cluster.id])
}

@Test func kubernetesDoctorChecksWithoutMutationsAndRepairsOnlyOnRequest() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    var client = fixture.client(root)
    client.readyTimeout = .zero
    _ = try await client.run(createDev)
    let before = await fixture.synced
    let check = Kubernetes.Action.doctor("dev", repair: false)
    let missingHome = root + "/unused"
    await #expect(throws: APIError.self) { try await fixture.client(missingHome).run(check) }
    #expect(!FileManager.default.fileExists(atPath: missingHome))
    await fixture.boot(unreadyChecks: 1)
    let api = await #expect(throws: APIError.self) { try await client.run(check) }
    #expect(api?.message.contains("API server") == true)
    for pods in [[], [dnsPod(after: -60)], [dnsPod(ready: "False", after: 1)]] {
        await fixture.network(proxyConfig: nil, dnsPods: pods)
        let dns = await #expect(throws: APIError.self) { try await client.run(check) }
        #expect(dns?.message.contains("cluster DNS") == true)
    }
    await fixture.network(proxyConfig: nil, dnsPods: [dnsPod(after: 1)])
    #expect(try await client.run(check).contains("API server: ready"))
    await fixture.setState("stopped")
    let stopped = await #expect(throws: APIError.self) { try await client.run(check) }
    #expect(stopped?.message.contains("--repair") == true)
    #expect(await fixture.starts.isEmpty)
    #expect(await fixture.synced == before)
    #expect(await fixture.kubectlCalls.allSatisfy { $0.first == "get" })
    await fixture.network(proxyConfig: proxyConfig("192.0.2.7"), dnsPods: [dnsPod(after: 1)])
    let report = try await client.run(.doctor("dev", repair: true))
    #expect(await fixture.proxyRestarts == 1)
    #expect(report.contains("cluster DNS: ready"))
    let id = await fixture.id
    #expect(await fixture.starts == [id])
    var replaced = try await fixture.inventory()
    replaced.nodes[id] = .init(created: .distantFuture, isCluster: true)
    await fixture.replace(replaced)
    let calls = await fixture.kubectlCalls
    for repair in [false, true] {
        await #expect(throws: APIError.self) { try await client.run(.doctor("dev", repair: repair)) }
    }
    #expect(await fixture.kubectlCalls == calls)
    #expect(await fixture.starts == [id])
}

@Test func kubernetesLifecycleIsScopedAndPersistent() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    let created = try await client.run(createDev)
    let id = await fixture.id
    #expect(id.hasPrefix("dockair-k8s-"))
    #expect(created.contains(id))
    let args = await fixture.calls
    #expect(args == [["create", "--name", id, "--cpus", "2", "--memory", "3g"]])
    let other = fixture.client(root + "/other")
    #expect(try await !other.run(.list).contains(id))
    await #expect(throws: APIError.self) { try await other.run(.delete("dev")) }
    await #expect(throws: APIError.self) { try await client.run(createDev) }
    let reopened = fixture.client(root)
    #expect(try await reopened.run(.list).contains("dev\trunning\t" + id))
    let status = try await reopened.run(.status("dev"))
    #expect(status.contains("Kubernetes: v1.35.5"))
    #expect(!status.contains("private fixture data"))
    let path = try await reopened.run(.kubeconfig("dev"))
    let expected = URL(fileURLWithPath: root + "/k8s/" + id + ".yaml")
    #expect(URL(fileURLWithPath: path).resolvingSymlinksInPath() == expected.resolvingSymlinksInPath())
    #expect(await fixture.lastConfig == path)
    #expect(try await reopened.run(.delete("dev")) == "Deleted dev")
    #expect(!FileManager.default.fileExists(atPath: path))
    #expect(await fixture.calls.count == 2)
    await #expect(throws: APIError.self) { try await client.run(.status("dev")) }
}

@Test func kubernetesRejectsInvalidResourcesAndUnsafePaths() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    for name in ["", "../dev", "A", "-dev", "dev-", "dev\n", String(repeating: "a", count: 64)] {
        await #expect(throws: APIError.self) { try await client.run(.create(name, cpus: 2, memory: "3g")) }
    }
    await #expect(throws: APIError.self) { try await client.run(.create("dev", cpus: 1, memory: "3g")) }
    await #expect(throws: APIError.self) { try await client.run(.create("dev", cpus: 2, memory: "1g")) }
    await #expect(throws: APIError.self) { try await fixture.client(root + "/a:b").run(createDev) }
    let fd = open(root + "/k8s", O_DIRECTORY | O_RDONLY)
    defer { close(fd) }
    try #require(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0)
    await #expect(throws: APIError.self) { try await client.run(createDev) }
    try #require(flock(fd, LOCK_UN) == 0)
    #expect(symlink("/dev/null", root + "/k8s/clusters.json") == 0)
    await #expect(throws: APIError.self) { try await client.run(createDev) }
    #expect(await fixture.calls.isEmpty)
}

/// A process that another task is spawning shares the descriptor until its `exec`, as the copy does here.
@Test func kubernetesOperationsReleaseALockThatAChildStillShares() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let client = ClusterFixture().client(root)
    try client.prepare()
    var directory = stat()
    try #require(stat(root + "/k8s", &directory) == 0)
    let inode = directory.st_ino
    let copy = try await client.exclusive {
        let lock = (0..<getdtablesize()).first { fd in
            var info = stat()
            return fstat(fd, &info) == 0 && info.st_ino == inode && info.st_mode & S_IFMT == S_IFDIR
        }
        return dup(try #require(lock))
    }
    defer { close(copy) }
    try await client.exclusive {}
}

@Test func kubernetesWorkerEndpointEditIsLocalAndRejectsUnknownServers() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let file = root + "/kubelet.conf"
    let url = URL(fileURLWithPath: file)
    let script = KubernetesRuntime.updateWorkerServer.replacingOccurrences(of: "/etc/kubernetes/", with: "$root/")
    try #require(!script.contains("/etc/"))
    // No system services: the guest's systemctl is a shell function and the file uses synthetic data.
    let stub = """
        root=$1; shift
        systemctl() {
            case "$1" in
                show) echo loaded ;;
                restart) test "$2" = kubelet ;;
                *) return 1 ;;
            esac
        }
        # Record what each flush could see: the new file before the rename, its directory after.
        sync() {
            test "$#" = 1 || return 1
            if test -d "$1"; then grep -c 192.0.2.2 "$1/kubelet.conf" >> "$log"; else echo file >> "$log"; fi
            test ! -e "$log.fail"
        }
        """
    let log = root + "-sync"
    defer { for path in [log, log + ".fail"] { try? FileManager.default.removeItem(atPath: path) } }
    let runner = ProcessRunner(binary: "/bin/sh", environment: ["PATH": "/usr/bin:/bin", "log": log])
    let old = "https://192.0.2.1:6443"
    let new = "https://192.0.2.2:6443"
    func update() async throws -> Int32 {
        let command = ["-c", stub + "\n" + script, "test", root, old + " " + new, new]
        let result = try await runner.run(command)
        #expect(result.stdout.isEmpty)
        return result.code
    }
    let original = proxyConfig("192.0.2.1") + "other: keep-me\n"
    try Data(original.utf8).write(to: url)
    #expect(try await update() == 0)
    // DockAir forgets the old address after this script succeeds, so the edit must already be on disk.
    #expect(try String(contentsOfFile: log, encoding: .utf8) == "file\n1\n")
    #expect(try await update() == 0)
    #expect(try String(contentsOf: url, encoding: .utf8) == original.replacingOccurrences(of: old, with: new))
    try Data().write(to: URL(fileURLWithPath: log + ".fail"))
    #expect(try await update() == 48)
    try FileManager.default.removeItem(atPath: log + ".fail")
    for invalid in ["no server", original + original, proxyConfig("192.0.2.9")] {
        try Data(invalid.utf8).write(to: url)
        #expect(try await update() != 0)
        #expect(try String(contentsOf: url, encoding: .utf8) == invalid)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root) == ["kubelet.conf"])
}

@Test func kubernetesTwoNodeRecoveryNeedsAReceiptAndSkipsUnchangedEndpoints() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    var client = fixture.client(root)
    client.readyTimeout = .zero
    _ = try await client.run(.create("dev", cpus: 2, memory: "3g", workers: 1))
    let receipt = try client.load()
    var legacy = receipt
    legacy["dev"]?.controlAddress = nil
    try client.save(legacy)
    let id = await fixture.id
    let worker = id + "-worker-1"
    var inventory = try await fixture.inventory()
    inventory.nodes[id]?.status = .stopped
    inventory.nodes[worker]?.status = .stopped
    await fixture.replace(inventory)
    await fixture.setState("stopped")
    let refused = await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
    #expect(refused?.status == 501)
    #expect(await fixture.starts.isEmpty)

    try client.save(receipt)
    await fixture.reportWorkerBoot(freshProxy: true)
    await fixture.setRoutes(
        worker: [["dst": "10.244.0.0/24", "gateway": "127.0.0.1"]],
        control: [["dst": "10.244.1.0/24", "gateway": "192.0.2.2"]])
    #expect(try await client.run(.start("dev")) == "Started dev")
    #expect(await fixture.starts == [id, worker])
    #expect(await fixture.endpointChanges.isEmpty)
    #expect(await fixture.kubectlCalls.allSatisfy { $0.first == "get" })
}

@Test(arguments: [false, true])
func kubernetesResumesBothBootsWithoutReplayingThem(secondOutage: Bool) async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    var client = fixture.client(root)
    client.readyTimeout = .zero
    _ = try await client.run(.create("dev", cpus: 2, memory: "3g", workers: 1))
    let id = await fixture.id
    let worker = id + "-worker-1"
    var inventory = try await fixture.inventory()
    inventory.nodes[id]?.status = .stopped
    inventory.nodes[worker]?.status = .stopped
    await fixture.replace(inventory)
    await fixture.setState("stopped")
    await fixture.changeControlIP("192.0.2.1")
    await fixture.network(proxyConfig: proxyConfig("127.0.0.1"), dnsPods: [])
    await fixture.boot(unreadyChecks: 1)
    let waiting = await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
    #expect(waiting?.status == 504)
    #expect(await fixture.starts == [id])
    #expect(try client.record("dev").recoveryAddresses == ["127.0.0.1"])
    #expect(await fixture.endpointChanges.isEmpty)
    #expect(await fixture.proxyRestarts == 0)

    // A custom endpoint must not be rewritten, even after a verified control-plane boot.
    await fixture.network(proxyConfig: proxyConfig("192.0.2.9"), dnsPods: [])
    let custom = await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
    #expect(custom?.status == 409)
    #expect(await fixture.starts == [id])
    #expect(await fixture.proxyRestarts == 0)
    await fixture.network(proxyConfig: proxyConfig("127.0.0.1"), dnsPods: [])
    await fixture.failRestarts(1)
    await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
    #expect(await fixture.proxyConfig == proxyConfig("192.0.2.1"))
    #expect(await fixture.starts == [id])

    // The DaemonSet, VM and kubelet restarts are independent failure boundaries.
    await fixture.fail(.workerUpdate)
    await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
    #expect(await fixture.starts == [id, worker])
    #expect(try client.record("dev").controlAddress == "127.0.0.1")
    #expect(try client.record("dev").recoveryAddresses == ["127.0.0.1", "192.0.2.1"])
    let finalIP = secondOutage ? "192.0.2.3" : "192.0.2.1"
    if secondOutage {
        // The shared ConfigMap has already moved but the worker hasn't acknowledged that change.
        await fixture.replace(inventory)
        await fixture.setState("stopped")
        await fixture.changeControlIP(finalIP)
    }
    await fixture.fail(.none)
    await fixture.reportWorkerBoot(freshProxy: true)
    await fixture.setRoutes(
        worker: [["dst": "10.244.0.0/24", "gateway": .string(finalIP)]],
        control: [["dst": "10.244.1.0/24", "gateway": "192.0.2.2"]])
    _ = try await client.run(.start("dev"))
    #expect(try client.record("dev").recoveryAddresses == nil)
    #expect(try client.record("dev").controlAddress == finalIP)
    _ = try await client.run(.start("dev"))
    let boots = secondOutage ? [id, worker, id, worker] : [id, worker]
    #expect(await fixture.starts == boots)
    #expect(await fixture.proxyRestarts == (secondOutage ? 2 : 1))
    let change = ["https://127.0.0.1:6443", "https://192.0.2.1:6443"]
    let retry = secondOutage ? change + ["https://192.0.2.3:6443"] : change
    #expect(await fixture.endpointChanges == [change, retry])
    let calls = await fixture.kubectlCalls
    #expect(calls.contains(["get", "--raw=/readyz", "--server=https://192.0.2.1:6443"]))
}

@Test func kubernetesRestartsOnlyTheLostWorkerAndWaitsForThisBoot() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    var client = fixture.client(root)
    client.readyTimeout = .zero
    _ = try await client.run(.create("dev", cpus: 2, memory: "3g", workers: 1))
    let id = await fixture.id
    let worker = id + "-worker-1"
    var inventory = try await fixture.inventory()
    inventory.nodes[id]?.status = .stopped
    await fixture.replace(inventory)
    await fixture.setState("degraded")
    await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
    inventory.nodes[worker]?.status = .stopped
    #expect(await fixture.starts.isEmpty)

    inventory.nodes[id]?.status = .running
    await fixture.replace(inventory)
    await fixture.setState("degraded")
    await fixture.boot(unreadyChecks: 1)
    await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
    #expect(await fixture.starts.isEmpty)
    // Even a Ready Node can describe the previous boot. A retry waits without booting twice.
    let stale = await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
    #expect(stale?.status == 504)
    #expect(await fixture.starts == [worker])
    await fixture.reportWorkerBoot()
    let toControl: JSON = ["dst": "10.244.0.0/24", "gateway": "127.0.0.1"]
    let toWorker: JSON = ["dst": "10.244.1.0/24", "gateway": "192.0.2.2"]
    let staleRoute: JSON = ["dst": "10.244.1.0/24", "gateway": "192.0.2.1"]
    for (workerRoutes, controlRoutes) in [([], [toWorker]), ([toControl], [staleRoute])] {
        await fixture.setRoutes(worker: workerRoutes, control: controlRoutes)
        let error = await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
        #expect(error?.message.contains("cross-node pod routing") == true)
    }
    await fixture.setRoutes(worker: [toControl], control: [toWorker])
    let diagnosis = await #expect(throws: APIError.self) { try await client.run(.doctor("dev", repair: false)) }
    #expect(diagnosis?.message.contains("worker Service proxy") == true)
    let oldProxy = await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
    #expect(oldProxy?.message.contains("worker Service proxy") == true)
    await fixture.reportWorkerBoot(freshProxy: true)
    let current = try await fixture.inventory()
    var changed = current
    changed.nodes[worker]?.address = "192.0.2.3"
    await fixture.replace(changed)
    let staleAddress = await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
    #expect(staleAddress?.status == 504)
    await fixture.replace(current)
    #expect(try await client.run(.start("dev")) == "dev is already running")
    #expect(await fixture.starts == [worker])
    let commands = await fixture.kubectlCalls
    #expect(commands.allSatisfy { $0.first == "get" })
}

/// Apple's create leaves the kubelet configuration and certificates in the guest's page cache. Losing
/// power within about 30 seconds left them empty, and the node could never join again.
@Test(arguments: [0, 1]) func kubernetesSyncsEveryNodeBeforeReportingSuccess(workers: Int) async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    _ = try await client.run(.create("dev", cpus: 2, memory: "3g", workers: workers))
    let id = await fixture.id
    let nodes = workers == 0 ? [id] : [id, id + "-worker-1"]
    #expect(await fixture.synced == nodes)
    // An image import and the repairs of a restart are lost in the same way.
    let app = KubernetesRuntime.Image(reference: "docker.io/lab/app:dev", id: "sha256:a")
    await fixture.stock(["lab/app:dev": app])
    _ = try await client.load("dev", images: ["lab/app:dev"])
    #expect(await fixture.synced == nodes + nodes)
    await fixture.reportWorkerBoot(freshProxy: true)
    await fixture.setRoutes(
        worker: [["dst": "10.244.0.0/24", "gateway": "127.0.0.1"]],
        control: [["dst": "10.244.1.0/24", "gateway": "192.0.2.2"]])
    _ = try await client.run(.start("dev"))
    #expect(await fixture.synced == nodes + nodes + nodes)
    await fixture.fail(.sync)
    await #expect(throws: APIError.self) { try await client.load("dev", images: ["lab/app:dev"]) }
    await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
    await fixture.fail(.none)
    _ = try await client.run(.delete("dev"))

    await fixture.fail(.sync)
    let error = await #expect(throws: APIError.self) {
        try await client.run(.create("dev", cpus: 2, memory: "3g", workers: workers))
    }
    #expect(error?.message.contains("dockair k8s delete dev") == true)
    // The cluster is confirmed as ours, so the advice in the error works.
    _ = try await client.run(.delete("dev"))
}

@Test func kubernetesWorkerReceiptCoversBothVMsAndTheEntireDeletePrefix() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    for count in [-1, 2] {
        await #expect(throws: APIError.self) {
            try await client.run(.create("dev", cpus: 2, memory: "3g", workers: count))
        }
    }
    #expect(await fixture.calls.isEmpty)
    _ = try await client.run(.create("dev", cpus: 2, memory: "3g", workers: 1))
    let id = await fixture.id
    let worker = id + "-worker-1"
    let original = try await fixture.inventory()
    let cluster = try #require(original.clusters[id])
    #expect(await fixture.calls.first?.suffix(2) == ["--workers", "count=1,cpus=2,memory=2g"])
    #expect(try await client.run(.status("dev")).contains("Worker: " + worker))
    _ = try await client.run(.kubeconfig("dev"))

    var gone = original
    gone.nodes[worker] = nil
    var replaced = original
    replaced.nodes[worker] = .init(created: Date(), isCluster: true, role: "worker")
    var extra = original
    extra.nodes[id + "-worker-unlisted"] = original.nodes[worker]
    var nested = original
    nested.clusters[worker] = cluster
    var role = original
    role.nodes[worker]?.role = "control-plane"
    var foreign = original
    foreign.nodes[worker] = .init(
        created: try #require(original.nodes[worker]?.created), isCluster: false, role: "worker")
    var detached = original
    detached.clusters[id] = .init(
        created: cluster.created, version: cluster.version, state: "running", nodes: [id], shared: false)
    detached.nodes[worker] = nil
    for changed in [gone, replaced, extra, nested, role, foreign, detached] {
        await fixture.replace(changed)
        await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
        #expect(try await client.run(.status("dev")).contains("State: changed"))
        await #expect(throws: APIError.self) { try await client.run(.delete("dev")) }
        await #expect(throws: APIError.self) { try await client.run(.kubeconfig("dev")) }
        await #expect(throws: APIError.self) { try await client.load("dev", images: ["app:dev"]) }
    }
    #expect(await fixture.calls.count == 1)
    await fixture.replace(original)
    let app = KubernetesRuntime.Image(reference: "docker.io/lab/app:dev", id: "sha256:a")
    await fixture.stock(["lab/app:dev": app])
    _ = try await client.load("dev", images: ["lab/app:dev"])
    let payload = Data("lab/app:dev".utf8)
    #expect(await fixture.imports == [payload, payload])
    #expect(await fixture.importNodes == [id, worker])
    #expect(await fixture.checkedNodes == [id, worker])
    _ = try await client.run(.delete("dev"))
    #expect(try await fixture.inventory().absent(id))
}

@Test func kubernetesRefusesReplacementOrUnexpectedWorkers() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    _ = try await client.run(createDev)
    let original = try await fixture.inventory()
    let id = await fixture.id
    let cluster = try #require(original.clusters[id])
    var different = original
    different.clusters[id] = .init(
        created: cluster.created.addingTimeInterval(0.1), version: cluster.version, state: cluster.state,
        nodes: [id], shared: false)
    var replacedNode = original
    replacedNode.nodes[id] = .init(created: Date(), isCluster: true)
    var worker = original
    worker.nodes[id + "-worker-1"] = .init(created: Date(), isCluster: true)
    let otherRoot = ClusterFixture.Inventory(root: "/another")
    for changed in [different, replacedNode, worker, otherRoot] {
        await fixture.replace(changed)
        await #expect(throws: APIError.self) { try await client.run(.delete("dev")) }
        await #expect(throws: APIError.self) { try await client.run(.kubeconfig("dev")) }
    }
    #expect(await fixture.calls.count == 1)
    await fixture.replace(original)
    _ = try await client.run(.delete("dev"))
}

@Test func kubernetesDoesNotAdoptAnAmbiguousCreateOrMistakeOutageForAbsence() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    await fixture.fail(.create)
    await #expect(throws: APIError.self) { try await client.run(createDev) }
    #expect(try await client.run(.status("dev")).contains("unconfirmed"))
    await #expect(throws: APIError.self) { try await client.run(.delete("dev")) }
    await fixture.fail(.offline)
    await #expect(throws: APIError.self) { try await client.run(.delete("dev")) }
    await fixture.fail(.none)
    await fixture.replace(.init(root: "/test/runtime"))
    #expect(try await client.run(.delete("dev")) == "Removed stale record for dev")
    #expect(await fixture.calls.count == 1)
}

@Test func kubernetesFailedDeleteKeepsReceiptAndConfig() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    _ = try await client.run(createDev)
    let path = try await client.run(.kubeconfig("dev"))
    #expect(chmod(path, 0o644) == 0)
    await #expect(throws: APIError.self) { try await client.run(.kubeconfig("dev")) }
    await fixture.fail(.delete)
    await #expect(throws: APIError.self) { try await client.run(.delete("dev")) }
    await fixture.fail(.orphan)
    await #expect(throws: APIError.self) { try await client.run(.delete("dev")) }
    #expect(try await client.run(.status("dev")).contains("changed"))
    #expect(FileManager.default.fileExists(atPath: path))
}

@Test func kubernetesRecoversFromTransientInventoryOutageAfterCreate() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    await fixture.failAfterCreate()
    let created = try await client.run(createDev)
    let id = await fixture.id
    #expect(created.contains(id))
    #expect(try await client.run(.status("dev")).contains("State: running"))
    #expect(try await client.run(.delete("dev")) == "Deleted dev")
}

@Test func kubernetesDeleteLeavesNoScratchKubeconfig() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    _ = try await client.run(createDev)
    let path = try await client.run(.kubeconfig("dev"))
    _ = try await client.run(.delete("dev"))
    let remaining = try FileManager.default.contentsOfDirectory(atPath: root + "/k8s")
    #expect(remaining == ["clusters.json"])
    #expect(!FileManager.default.fileExists(atPath: path))
}

@Test func kubernetesMissingKubeconfigDoesNotLoseOwnership() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    await fixture.fail(.noConfig)
    await #expect(throws: APIError.self) { try await client.run(createDev) }
    #expect(try await client.run(.status("dev")).contains("Kubeconfig: unavailable"))
    _ = try await client.run(.delete("dev"))
    #expect(await fixture.calls.count == 2)
}

@Test func kubernetesInterruptedCreateFinishesThenDeletesTheCluster() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    let (gate, release) = AsyncStream.makeStream(of: Void.self)
    await fixture.hold(gate)
    let creation = Task { try await client.run(createDev) }
    try await eventually { await !fixture.calls.isEmpty }
    // Reads work while a create holds the lock; changes do not.
    #expect(try await client.run(.status("dev")).contains("State: missing"))
    #expect(try await client.run(.list).contains("dev\t"))
    await #expect(throws: APIError.self) { try await client.run(.delete("dev")) }
    creation.cancel()
    release.finish()
    let result = await creation.result
    #expect(throws: APIError.self) { try result.get() }
    #expect(String(describing: result).contains("interrupted"))
    let id = await fixture.id
    #expect(await fixture.calls.map { $0.prefix(3) } == [["create", "--name", id], ["delete", "--name", id]])
    #expect(try await !client.run(.list).contains("dev"))
}

@Test func kubernetesInterruptedCreateDeletesOnlyItsOwnCluster() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    func interrupt(_ action: Kubernetes.Action) async throws -> String {
        let (gate, release) = AsyncStream.makeStream(of: Void.self)
        await fixture.hold(gate)
        let calls = await fixture.calls.count
        let creation = Task { try await client.run(action) }
        try await eventually { await fixture.calls.count > calls }
        creation.cancel()
        release.finish()
        return String(describing: await creation.result)
    }
    // Apple can report success without a kubeconfig; the cluster exists all the same.
    await fixture.fail(.noConfig)
    #expect(try await interrupt(createDev).contains("new cluster was deleted"))
    #expect(await fixture.live.clusters.isEmpty)
    await fixture.fail(.delete)
    #expect(try await interrupt(createDev).contains("new cluster remains"))
    await fixture.fail(.none)
    #expect(try await client.run(.status("dev")).contains("State: running"))
    // A second create of the same name fails before it makes anything.
    let calls = await fixture.calls.count
    let duplicate = Task { try await client.run(createDev) }
    duplicate.cancel()
    let refused = await duplicate.result
    #expect(throws: (any Error).self) { try refused.get() }
    #expect(await fixture.calls.count == calls)
    #expect(try await client.run(.status("dev")).contains("State: running"))
}

/// Apple copies these into the node; without them a node behind a proxy cannot pull images.
@Test func kubernetesPassesProxySettingsButNotOtherVariables() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let script = """
        #!/bin/sh
        if [ "$1" = system ]; then
            echo '{"status":"running","client":{"version":"1.8.0"},"server":{"version":"1.8.0"},"paths":{"appRoot":"/r"}}'
        else
            env > '\(root)/seen'
        fi
        """
    try script.write(toFile: root + "/container", atomically: true, encoding: .utf8)
    try #require(chmod(root + "/container", 0o700) == 0)
    let runtime = KubernetesRuntime.apple(
        root + "/container",
        environment: [
            "PATH": "/usr/bin:/bin", "HTTPS_PROXY": "http://proxy.test:3128", "no_proxy": "internal.test",
            "GITHUB_TOKEN": "hidden",
        ])
    try await runtime.invoke(["create"], root + "/config", "/r")
    let seen = try String(contentsOfFile: root + "/seen", encoding: .utf8).split(separator: "\n")
    #expect(seen.contains("HTTPS_PROXY=http://proxy.test:3128"))
    #expect(seen.contains("no_proxy=internal.test"))
    #expect(seen.contains { $0 == "KUBECONFIG=\(root)/config" })
    #expect(!seen.contains { $0.hasPrefix("GITHUB_TOKEN") })
    await #expect(throws: APIError.self) { try await runtime.invoke(["create"], root + "/config", "/other") }
}

@Test func kubernetesStartsAStoppedClusterAndWaitsForItsAPIServer() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
    _ = try await client.run(createDev)
    let path = try await client.run(.kubeconfig("dev"))
    #expect(try await client.run(.start("dev")) == "dev is already running")
    #expect(await fixture.starts.isEmpty)
    await fixture.setState("stopped")
    await fixture.boot(unreadyChecks: 2)
    // A busy service can miss a request.
    await fixture.failAfterStart()
    #expect(try await client.run(.start("dev")) == "Started dev")
    #expect(await fixture.starts == [fixture.id])
    #expect(await fixture.unreadyChecks == -1)
    #expect(try await client.run(.kubeconfig("dev")) == path)
}

@Test func kubernetesStartRefusesAClusterItDoesNotOwn() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    _ = try await client.run(createDev)
    await fixture.setState("stopped")
    let id = await fixture.id
    let original = try await fixture.inventory()
    var replaced = original
    replaced.nodes[id] = .init(created: Date(), isCluster: true)
    for changed in [replaced, .init(root: "/another"), .init(root: original.root)] {
        await fixture.replace(changed)
        await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
    }
    #expect(await fixture.starts.isEmpty)
}

@Test func kubernetesStartReportsANodeThatFailsOrStops() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    _ = try await client.run(createDev)
    await fixture.setState("stopped")
    await fixture.fail(.start)
    let failed = await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
    #expect(String(describing: failed).contains("port in use"))
    await fixture.fail(.none)
    await fixture.boot(unreadyChecks: 100, diesAfter: 1)
    let stopped = await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
    #expect(String(describing: stopped).contains("stopped while starting"))
    #expect(try await client.run(.status("dev")).contains("State: stopped"))
    await fixture.boot(unreadyChecks: 100)
    var impatient = client
    impatient.readyTimeout = .zero
    let slow = await #expect(throws: APIError.self) { try await impatient.run(.start("dev")) }
    #expect(slow?.message == "dev started, but its API server was not ready in time (not ready)")
}

/// Everything after the boot runs through the CLI. Without it, the node would start and the wait fail.
@Test func kubernetesStartChecksTheCLIFirst() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    _ = try await client.run(createDev)
    await fixture.fail(.cli)
    for state in ["running", "stopped"] {
        await fixture.setState(state)
        let failed = await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
        #expect(failed?.message == "no matching CLI")
    }
    #expect(await fixture.starts.isEmpty)
}

@Test func kubernetesStartHoldsTheLockOnlyWhileItBoots() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    _ = try await client.run(createDev)
    await fixture.setState("stopped")
    let lock = open(root + "/k8s", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
    await #expect(throws: APIError.self) { try await client.run(.start("dev")) }
    #expect(await fixture.starts.isEmpty)
    unlockAndClose(lock)
    // A cluster that never becomes ready can be deleted during the wait.
    await fixture.boot(unreadyChecks: 1000)
    let start = Task { try await client.run(.start("dev")) }
    try await eventually { await fixture.unreadyChecks < 1000 }
    #expect(try await client.run(.delete("dev")) == "Deleted dev")
    let ended = await #expect(throws: APIError.self) { try await start.value }
    #expect(String(describing: ended).contains("stopped while starting (missing)"))
}

@Test func kubernetesStartRepairsTheServiceProxyAndWaitsForLiveDNS() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    _ = try await client.run(createDev)
    await fixture.setState("stopped")
    // The first status is from before the stop, and the last start time is cut to whole seconds.
    await fixture.network(
        proxyConfig: proxyConfig("192.168.64.139"),
        dnsPods: [dnsPod(after: -3600), dnsPod(ready: "False", after: 5), dnsPod(after: -1)])
    #expect(try await client.run(.start("dev")) == "Started dev")
    #expect(await fixture.proxyConfig == proxyConfig("127.0.0.1"))
    #expect(await fixture.dnsQueries == 3)
    #expect(await fixture.proxyRestarts == 1)
    // Later boots find the loopback address and restart nothing.
    await fixture.setState("stopped")
    #expect(try await client.run(.start("dev")) == "Started dev")
    #expect(await fixture.proxyRestarts == 1)
    #expect(await fixture.kubectlCalls.filter { $0[0] == "patch" && $0[1] == "configmap" }.count == 1)
}

/// The next start must finish the repair, and must not trust a pod status from before the stop only
/// because the node already runs.
@Test func kubernetesStartFinishesWhatAnInterruptedOneLeft() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = ClusterFixture()
    let client = fixture.client(root)
    _ = try await client.run(createDev)
    await fixture.setState("stopped")
    await fixture.network(
        proxyConfig: proxyConfig("192.168.64.139"), dnsPods: [dnsPod(after: -3600), dnsPod(after: 5)])
    await fixture.failRestarts(1000)
    let start = Task { try await client.run(.start("dev")) }
    try await eventually { await fixture.failedRestarts < 1000 }
    start.cancel()
    await #expect(throws: CancellationError.self) { try await start.value }
    #expect(try await client.run(.status("dev")).contains("State: running"))
    // The new address is stored, but the running kube-proxy still has the old one.
    #expect(await fixture.proxyConfig == proxyConfig("127.0.0.1"))
    #expect(await fixture.proxyRestarts == 0)
    #expect(await fixture.dnsQueries == 0)
    await fixture.failRestarts(1)
    #expect(try await client.run(.start("dev")) == "dev is already running")
    #expect(await fixture.proxyRestarts == 1)
    #expect(await fixture.dnsQueries == 2)
}
