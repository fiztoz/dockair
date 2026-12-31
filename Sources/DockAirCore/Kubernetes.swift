import ContainerAPIClient
import ContainerClusterServiceClient
import ContainerResource
import Darwin
import Foundation
import Synchronization

/// The native cluster command owns provisioning. Use the XPC inventory directly:
/// `container list` hides nodes and the CLI's ISO dates lose sub-second identity.
struct KubernetesRuntime: Sendable {
    struct Cluster: Sendable {
        let created: Date
        let version: String
        let state: String
        let nodes: [String]
        let shared: Bool
    }

    struct Node: Sendable {
        let created: Date
        let isCluster: Bool
        var address: String?
        /// When the current or last boot began.
        var started: Date?
        var role: String?
        var status: RuntimeStatus = .running
        var jobLabel: String?
        var mounts: [Filesystem] = []
        /// Non-nil only for an isolated VM whose actual launch configuration is offline.
        var offlineCommand: [String]?
    }

    struct Inventory: Sendable {
        let root: String
        var clusters: [String: Cluster] = [:]
        var nodes: [String: Node] = [:]

        // Apple's ClusterDelete also discovers workers by prefix, even if they
        // aren't in the stored configuration (ClusterHelper.swift:211–225).
        func hasWorkers(_ id: String, except worker: String? = nil) -> Bool {
            let prefix = ClusterConfiguration.workerNamePrefix(cluster: id)
            return nodes.keys.contains { $0.hasPrefix(prefix) && $0 != worker }
                || clusters.keys.contains { $0.hasPrefix(prefix) }
        }

        func absent(_ id: String) -> Bool { clusters[id] == nil && nodes[id] == nil && !hasWorkers(id) }
    }

    var inventory: @Sendable () async throws -> Inventory
    var invoke: @Sendable ([String], String, String) async throws -> Void
    /// Fails unless the CLI that runs `kubectl` belongs to the running service: runtime root.
    var checkCLI: @Sendable (String) async throws -> Void
    /// Boots a stopped node with its existing disk: native name.
    var start: @Sendable (String) async throws -> Void
    /// The running Linux guest's kernel boot identifier, not the sticky Kubernetes Node identity.
    var bootID: @Sendable (String, String) async throws -> UUID?
    /// Writes a node's cached file changes to its disk: native name, runtime root.
    var sync: @Sendable (String, String) async throws -> Void
    /// Repair just the worker kubelet's API endpoint: VM, runtime root, old server, new server.
    var updateWorker: @Sendable (String, String, [String], String) async throws -> Void
    /// IPv4 routes in the VM, never the Mac's routing table.
    var routes: @Sendable (String, String) async throws -> [JSON]
    /// Runs the node's own kubectl as cluster administrator: arguments, input, native name, runtime root.
    var kubectl: @Sendable ([String], Data?, String, String) async throws -> Data
    /// Writes local images to an archive: names, archive path.
    var exportImages: @Sendable ([String], String) async throws -> [Image]
    /// Imports an archive into the node's containerd: archive, native name, runtime root.
    var importImages: @Sendable (FileHandle, String, String) async throws -> Void
    /// The ID of the image that Kubernetes would run: reference, native name, runtime root.
    var imageID: @Sendable (String, String, String) async throws -> String?
    var podVM: PodVMRuntime?
    var volumeRuntime: IsolatedVolumeRuntime?

    static func apple(
        _ binary: String, environment inherited: [String: String] = ProcessInfo.processInfo.environment
    ) -> Self {
        // `cluster create` copies the proxy variables into the node, which pulls its own images
        // (upstream ClusterHelper.swift:56, ClusterHelper+Networking.swift:30–41).
        let proxies = ["HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY"]
        let allowed = Set(["PATH", "HOME", "USER", "TMPDIR"] + proxies + proxies.map { $0.lowercased() })
        let environment = inherited.filter { allowed.contains($0.key) }

        /// A CLI for a different service would act on a different inventory.
        @Sendable func runner(_ root: String, _ extra: [String: String] = [:]) async throws -> ProcessRunner {
            let runner = ProcessRunner(
                binary: try executablePath(binary), environment: environment.merging(extra) { $1 })
            let status = try await runner.run(["system", "status", "--format", "json"])
            guard status.code == 0, let info = try? JSON.decode(status.stdout), info["status"] == "running",
                compatibleRuntimeVersion(info["client"]["version"].string),
                info["server"]["version"] == info["client"]["version"],
                info["paths"]["appRoot"].string.hasPrefix("/"),
                URL(fileURLWithPath: info["paths"]["appRoot"].string).standardizedFileURL.path == root
            else { throw invalid("dockair k8s requires a matching Apple Container 1.8.x CLI and running service") }
            return runner
        }
        return Self(
            inventory: {
                let health: SystemHealth
                do { health = try await ClientHealthCheck.ping(timeout: .seconds(10)) } catch {
                    throw APIError(
                        503,
                        "Apple Container's service did not answer: \(error.localizedDescription). It does not start "
                            + "with the Mac; run container system start --disable-kernel-install --timeout 30")
                }
                guard compatibleRuntimeVersion(health.apiServerVersion) else {
                    throw invalid("dockair k8s requires Apple Container 1.8.x")
                }
                var result = Inventory(root: health.appRoot.standardizedFileURL.path)
                for item in try await ClusterClient().list() {
                    let config = item.configuration
                    result.clusters[item.name] = Cluster(
                        created: config.creationDate, version: config.kubernetesVersion,
                        state: item.status.state.rawValue,
                        nodes: config.nodes.map(\.name), shared: config.sharedImageStore)
                }
                for item in try await ContainerClient().list() {
                    let config = item.configuration
                    result.nodes[item.id] = Node(
                        created: config.creationDate,
                        isCluster: config.labels[ResourceLabelKeys.plugin] == ResourcePluginValues.cluster,
                        address: item.networks.first?.ipv4Address.address.description, started: item.startedDate,
                        role: config.labels[ResourceLabelKeys.role], status: item.status,
                        jobLabel: config.labels[IsolatedPod.label], mounts: config.mounts)
                    if config.labels[IsolatedPod.label] != nil, config.runtimeHandler == "container-runtime-linux",
                        config.networks.isEmpty, item.networks.isEmpty,
                        config.publishedPorts.isEmpty, config.publishedSockets.isEmpty, !config.ssh,
                        !config.virtualization
                    {
                        let process = config.initProcess
                        result.nodes[item.id]?.offlineCommand = [process.executable] + process.arguments
                    }
                }
                return result
            },
            invoke: { args, path, root in
                let runner = try await runner(root, ["KUBECONFIG": path])
                let creating = args[0] == "create"
                let result = try await runner.run(["cluster"] + args, timeout: .seconds(creating ? 600 : 120))
                // A kubeconfig parse error can include credentials. Do not forward arbitrary CLI output.
                guard result.code == 0 else {
                    throw APIError(
                        502, "container cluster \(args[0]) failed (exit \(result.code)); check container cluster list")
                }
            },
            checkCLI: { _ = try await runner($0) },
            start: { id in
                // `container start` hides cluster nodes and then makes this same call
                // (upstream ContainerStart.swift), so ask the service directly.
                let client = ContainerClient()
                do {
                    try await client.bootstrap(id: id, stdio: [nil, nil, nil]).start()
                } catch {
                    try? await client.stop(id: id)
                    throw APIError(502, "could not start the cluster node: \(error)")
                }
            },
            bootID: { id, root in
                let command = ["exec", id, "head", "-n", "1", "/proc/sys/kernel/random/boot_id"]
                let result = try await runner(root).run(command, timeout: .seconds(10))
                guard result.code == 0 else { return nil }
                let boot = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
                return UUID(uuidString: boot)
            },
            sync: { id, root in
                let result = try await runner(root).run(["exec", id, "sync"], timeout: .seconds(60))
                guard result.code == 0 else { throw APIError(502, "sync failed in \(id) (exit \(result.code))") }
            },
            updateWorker: { id, root, allowed, server in
                let command = [
                    "exec", id, "sh", "-c", Self.updateWorkerServer, "dockair", allowed.joined(separator: " "), server,
                ]
                let result = try await runner(root).run(command, timeout: .seconds(60))
                switch result.code {
                case 0: return
                case 45...47:
                    throw conflict("unexpected worker kubelet API endpoint; refusing to overwrite it")
                case 48:
                    throw APIError(502, "could not save the worker kubelet endpoint; retry start")
                case 49, 50:
                    throw APIError(502, "worker kubelet restart failed; retry start")
                default:
                    throw APIError(502, "worker kubelet update failed (exit \(result.code)); check the guest")
                }
            },
            routes: { id, root in
                let command = ["exec", id, "ip", "-j", "-4", "route", "show"]
                let result = try await runner(root).run(command, timeout: .seconds(10))
                guard result.code == 0 else { throw APIError(502, "could not read Kubernetes node routes") }
                return try JSON.decode(result.stdout).array
            },
            kubectl: { args, input, id, root in
                let runner = try await runner(root)
                var stdin: FileHandle?
                if let input {
                    // A pipe holds at least 16 KiB before a write needs a reader; Service manifests are far smaller.
                    guard input.count <= 16 << 10 else { throw invalid("Kubernetes manifest is too large") }
                    let pipe = Pipe()
                    try pipe.fileHandleForWriting.write(contentsOf: input)
                    try pipe.fileHandleForWriting.close()
                    stdin = pipe.fileHandleForReading
                }
                let command = ["exec"] + (input == nil ? [] : ["-i"]) + [id, "/bin/kubectl"]
                let options = ["--kubeconfig=/etc/kubernetes/admin.conf", "--request-timeout=10s"]
                let result = try await runner.run(command + options + args, timeout: .seconds(15), stdin: stdin)
                guard result.code == 0 else {
                    if String(decoding: result.stderr, as: UTF8.self).contains("(NotFound)") {
                        throw APIError(404, "kubectl found no such object")
                    }
                    throw APIError(502, "kubectl \(args[0]) failed in the cluster node (exit \(result.code))")
                }
                return result.stdout
            },
            exportImages: { try await exportImages($0, to: $1) },
            importImages: { archive, id, root in
                // `ctr` defaults to a transfer service that cannot unpack for the node's native snapshotter.
                let command = [
                    "ctr", "--namespace", "k8s.io", "images", "import", "--local", "--snapshotter", "native",
                ]
                let result = try await runner(root).run(
                    ["exec", "-i", id] + command + ["-"], timeout: .seconds(1800), stdin: archive)
                guard result.code == 0 else {
                    let reason = String(decoding: result.stderr, as: UTF8.self).split(separator: "\n").last ?? ""
                    throw APIError(
                        502, "image import failed in the cluster node (exit \(result.code)): \(reason.prefix(300))")
                }
            },
            imageID: { reference, id, root in
                let query = [
                    "crictl", "inspecti", "--output", "go-template", "--template", "{{.status.id}}", reference,
                ]
                let result = try await runner(root).run(["exec", id] + query, timeout: .seconds(15))
                guard result.code == 0 else { return nil }
                return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            },
            podVM: .apple { try await runner($0) }, volumeRuntime: .apple)
    }
}

/// Closing alone can leave the file locked: a process that is being spawned at this moment shares the
/// descriptor until its `exec`.
func unlockAndClose(_ fd: Int32) {
    flock(fd, LOCK_UN)
    close(fd)
}

/// Local aliases are never passed to the runtime. Persist the intent before
/// provisioning; an ambiguous result must not become permission to delete.
public struct Kubernetes: Sendable {
    public enum Action: Sendable {
        case create(String, cpus: Int64, memory: String, workers: Int = 0)
        case list
        case status(String)
        case doctor(String, repair: Bool)
        case kubeconfig(String)
        case start(String)
        case delete(String)
    }

    struct Identity: Codable, Equatable {
        let cluster: Date
        let node: Date
        // Older receipts have no worker and can never authorize deleting one.
        var worker: Date?
    }

    struct Record: Codable {
        let uuid: UUID
        let root: String
        var identity: Identity?
        /// Last verified worker API destination. Older receipts cannot authorize rewriting it.
        var controlAddress: String?
        /// Set before the first boot. Every API address verified during an unfinished recovery
        /// remains eligible if another power loss interrupts an endpoint update.
        var recoveryAddresses: [String]?
        var isolated: IsolatedPod?
        var volumes: [String: IsolatedVolume]?
        var id: String { "dockair-k8s-" + uuid.uuidString.lowercased() }

        var workerID: String { ClusterConfiguration.workerName(cluster: id, index: 1) }
        var nodeIDs: [String] { identity?.worker == nil ? [id] : [id, workerID] }

        func current(_ inventory: KubernetesRuntime.Inventory) -> Identity? {
            guard inventory.root == root, let cluster = inventory.clusters[id], !cluster.shared,
                let node = inventory.nodes[id], node.isCluster
            else { return nil }
            if cluster.nodes == [id], !inventory.hasWorkers(id) {
                return Identity(cluster: cluster.created, node: node.created)
            }
            // Apple Container 1.8.0: ClusterConfiguration.make orders the control plane first.
            // ClusterDelete also finds workers by prefix, so an extra sibling vetoes ownership.
            guard cluster.nodes == [id, workerID], node.role == ClusterConfiguration.controlPlaneRole,
                let worker = inventory.nodes[workerID], worker.isCluster,
                worker.role == ClusterConfiguration.workerRole,
                !inventory.hasWorkers(id, except: workerID)
            else { return nil }
            return Identity(cluster: cluster.created, node: node.created, worker: worker.created)
        }

        func state(_ inventory: KubernetesRuntime.Inventory) -> String {
            if inventory.root != root { return "different-runtime" }
            if inventory.absent(id) { return "missing" }
            guard let identity else { return "unconfirmed" }
            guard current(inventory) == identity, let cluster = inventory.clusters[id] else { return "changed" }
            return cluster.state
        }

        func owned(_ inventory: KubernetesRuntime.Inventory) -> Bool {
            identity != nil && current(inventory) == identity
        }
    }

    let directory: URL
    let runtime: KubernetesRuntime
    var readyTimeout = Duration.seconds(180)

    public init(directory: String, binary: String? = nil) {
        self.init(
            directory: directory,
            runtime: .apple(binary ?? ProcessInfo.processInfo.environment["DOCKAIR_CONTAINER"] ?? "container"))
    }

    init(directory: String, runtime: KubernetesRuntime) {
        self.directory = URL(fileURLWithPath: directory).standardizedFileURL.appendingPathComponent("k8s")
        self.runtime = runtime
    }

    private var database: URL { directory.appendingPathComponent("clusters.json") }

    private func config(_ record: Record) -> String {
        directory.appendingPathComponent(record.id + ".yaml").path
    }

    func privateFile(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid()
            && info.st_mode & 0o077 == 0 && info.st_nlink == 1 && info.st_size > 0
    }

    func load() throws -> [String: Record] {
        var info = stat()
        if lstat(database.path, &info) != 0 && errno == ENOENT { return [:] }
        guard privateFile(database.path) else { throw invalid("unsafe Kubernetes ownership file: \(database.path)") }
        return try JSONDecoder().decode([String: Record].self, from: Data(contentsOf: database))
    }

    func save(_ records: [String: Record]) throws {
        let temporary = directory.appendingPathComponent(newID())
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer {
            close(fd)
            unlink(temporary.path)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: JSONEncoder().encode(records))
        try handle.synchronize()
        guard rename(temporary.path, database.path) == 0 else { throw POSIXError(.EIO) }
        // The intent must survive a crash before native creation; a rename alone is not durable.
        let opened = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard opened >= 0 else { throw POSIXError(.EIO) }
        defer { close(opened) }
        guard fsync(opened) == 0 else { throw POSIXError(.EIO) }
    }

    func prepare(readOnly: Bool = false) throws {
        // Apple splits KUBECONFIG on ':'. Never let a path select a second file.
        guard !directory.path.contains(":"), !directory.path.contains(where: \.isNewline) else {
            throw invalid("Kubernetes data directory must not contain a colon or newline")
        }
        if readOnly {
            var info = stat()
            guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                info.st_uid == getuid(), info.st_mode & 0o077 == 0
            else { throw invalid("missing or unsafe Kubernetes state directory") }
        } else {
            try privateDirectory(directory.path)
        }
    }

    /// Serializes changes. Apple's CLI runs in its own process group and keeps going if DockAir exits,
    /// which would strand a cluster without a confirmed identity. The operation therefore ignores
    /// cancellation once it has started.
    func exclusive<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let directory = directory
        return try await Task {
            let lock = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard lock >= 0 else { throw invalid("cannot open Kubernetes data directory") }
            defer { unlockAndClose(lock) }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                throw conflict("another dockair k8s operation is in progress")
            }
            return try await operation()
        }.value
    }

    /// Reads need no lock: records are replaced atomically, so `status` works during a long `create`.
    public func run(_ action: Action) async throws -> String {
        if case .doctor = action {
            try prepare(readOnly: true)
        } else {
            try prepare()
        }
        switch action {
        case .create(let name, let cpus, let memory, let workers):
            let interrupted = Mutex(false)
            return try await withTaskCancellationHandler {
                try await exclusive {
                    try await create(name, cpus: cpus, memory: memory, workers: workers) {
                        interrupted.withLock { $0 }
                    }
                }
            } onCancel: {
                interrupted.withLock { $0 = true }
            }
        case .doctor(let name, let repair):
            if repair {
                let (started, _) = try await recover(name)
                return try await diagnose(name, started)
            }
            return try await diagnose(name, record(name))
        case .start(let name):
            let (_, booted) = try await recover(name)
            return booted ? "Started \(name)" : "\(name) is already running"
        case .delete(let name):
            return try await exclusive { try await delete(name) }
        case .list:
            let records = try load()
            let inventory = try await runtime.inventory()
            var lines = ["NAME\tSTATE\tNATIVE NAME"]
            for (name, record) in records.sorted(by: { $0.key < $1.key }) {
                lines.append("\(name)\t\(record.state(inventory))\t\(record.id)")
            }
            return lines.joined(separator: "\n")
        case .status(let name):
            let record = try record(name)
            let inventory = try await runtime.inventory()
            let owned = record.owned(inventory)
            let worker = owned && record.identity?.worker != nil ? "\nWorker: \(record.workerID)" : ""
            let forwards = try activeForwards(record).map { "\nForward: \($0)" }.joined()
            return """
                Name: \(name)
                Native name: \(record.id)
                State: \(record.state(inventory))
                Kubernetes: \(owned ? inventory.clusters[record.id]?.version ?? "unknown" : "unknown")
                Kubeconfig: \(owned && privateFile(config(record)) ? "available" : "unavailable")
                """ + worker + forwards + (record.isolated.map { "\nIsolated pod: \($0.name) (\($0.vm))" } ?? "")
        case .kubeconfig(let name):
            let record = try record(name)
            let inventory = try await runtime.inventory()
            guard record.owned(inventory), privateFile(config(record)) else {
                throw invalid("no verified private kubeconfig for \(name) (\(record.state(inventory)))")
            }
            return config(record)
        }
    }

    func record(_ name: String) throws -> Record {
        guard let record = try load()[name] else { throw missing("DockAir Kubernetes cluster", name) }
        return record
    }

    private func create(
        _ name: String, cpus: Int64, memory: String, workers: Int, interrupted: @Sendable () -> Bool
    ) async throws -> String {
        var records = try load()
        guard name.utf8.count <= 63, name.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]*[a-z0-9])?/) != nil else {
            throw invalid("use 1–63 lowercase letters, digits or internal hyphens for the cluster name")
        }
        guard records[name] == nil else {
            throw conflict("cluster \(name) already recorded; check dockair k8s status \(name)")
        }
        guard cpus >= 2, memory.first?.isNumber == true, try Parser.memoryInBytes(memory) >= (2 << 30) else {
            throw invalid("Kubernetes requires at least 2 CPUs and 2 GiB of memory")
        }
        guard workers == 0 || workers == 1 else { throw invalid("--workers must be 0 or 1") }
        _ = try Parser.cpus(cpus)
        let before = try await runtime.inventory()
        var record = Record(uuid: UUID(), root: before.root)
        let path = config(record)
        var info = stat()
        guard before.absent(record.id), lstat(path, &info) != 0, errno == ENOENT else {
            throw conflict("generated Kubernetes name already in use")
        }
        records[name] = record
        try save(records)
        do {
            var args = ["create", "--name", record.id, "--cpus", String(cpus), "--memory", memory]
            if workers == 1 { args += ["--workers", "count=1,cpus=2,memory=2g"] }
            try await runtime.invoke(args, path, before.root)
            // A transient inventory failure here must not strand a cluster we just created.
            var identity: Identity?
            for attempt in 0..<3 {
                if let after = try? await runtime.inventory(), let found = record.current(after),
                    (found.worker != nil) == (workers == 1)
                {
                    identity = found
                    if workers == 1 { record.controlAddress = after.nodes[record.id]?.address }
                    break
                }
                if attempt < 2 { try await Task.sleep(for: .seconds(2)) }
            }
            guard let identity else {
                throw conflict("could not confirm the new cluster and node")
            }
            record.identity = identity
            records[name] = record
            try save(records)
        } catch {
            throw APIError(
                502, "\(error). Check dockair k8s status \(name) (native name \(record.id)) before retrying.")
        }
        // Only here is the cluster known to be the one this call created.
        if interrupted() {
            do { _ = try await delete(name) } catch {
                throw APIError(502, "creation of \(name) was interrupted, but the new cluster remains: \(error)")
            }
            throw conflict("creation of \(name) was interrupted; the new cluster was deleted")
        }
        // Apple's create can succeed even if merging the kubeconfig failed.
        guard privateFile(path) else {
            throw invalid(
                "cluster \(name) lacks a private kubeconfig; run dockair k8s delete \(name) before recreating it")
        }
        // Apple's create returns with the kubelet configuration and certificates still in each guest's page
        // cache. Without this, a power loss in the next half minute leaves them empty for good.
        do {
            for node in record.nodeIDs { try await runtime.sync(node, record.root) }
        } catch {
            throw APIError(
                502,
                "cluster \(name) runs, but its files may not survive a power loss (\(error)); "
                    + "run dockair k8s delete \(name) and create it again")
        }
        return "Created \(name) (\(record.id))\nKubeconfig: \(path)"
    }

    func recover(_ name: String, expected: DashboardCluster? = nil) async throws -> (Record, Bool) {
        let (record, booted) = try await exclusive {
            if let expected { try expected.verify(self.record(name)) }
            return try await start(name)
        }
        // Outside the lock and cancellable: an interrupted wait leaves the node starting.
        if record.recoveryAddresses != nil { try await resumeWorker(name, record) }
        try await waitUntilReady(name, record)
        // Apple's entrypoint and the repairs rewrote certificates and configuration during this boot.
        for node in record.nodeIDs { try await runtime.sync(node, record.root) }
        return (record, booted)
    }

    /// One snapshot, not the mutating readiness loop used by start.
    func diagnose(_ name: String, _ expected: Record) async throws -> String {
        let current = try record(name)
        let live = try await runtime.inventory()
        let state = current.state(live)
        guard current.uuid == expected.uuid, current.owned(live) else {
            throw conflict("\(name): cannot verify ownership (\(state)); inspect \(expected.id) manually")
        }
        let hint = "run dockair k8s doctor \(name) --repair to attempt start recovery"
        guard current.recoveryAddresses == nil else { throw conflict("\(name): unfinished recovery; \(hint)") }
        guard state == "running", current.nodeIDs.allSatisfy({ live.nodes[$0]?.status == .running }),
            let boot = live.nodes[current.id]?.started
        else { throw conflict("\(name): native nodes not ready (\(state)); \(hint)") }
        guard privateFile(config(current)) else { throw invalid("\(name): missing or unsafe private kubeconfig") }
        try await runtime.checkCLI(current.root)
        var stage = "API server"
        var lines = ["Cluster: \(name)", "Native nodes: \(current.nodeIDs.count) running", "Kubeconfig: private"]
        do {
            let response = try await runtime.kubectl(["get", "--raw=/readyz"], nil, current.id, current.root)
            guard response == Data("ok".utf8) else { throw APIError(502, "not ready") }
            lines.append("API server: ready")
            if current.identity?.worker != nil {
                stage = "worker readiness"
                if let pending = try await workerPending(current, live) {
                    stage = pending
                    throw APIError(502, "not ready")
                }
                lines.append("Worker registration, routes and Service proxy: ready")
            } else {
                stage = "cluster DNS"
                guard try await answersDNS(current, since: boot - 2, allowMissing: false) else {
                    throw APIError(502, "not ready")
                }
            }
        } catch {
            try Task.checkCancellation()
            throw APIError(502, "\(name): \(stage) not ready or unreachable; \(hint)")
        }
        lines.append("cluster DNS: ready")
        return lines.joined(separator: "\n")
    }

    private func start(_ name: String) async throws -> (Record, Bool) {
        var records = try load()
        guard var record = records[name] else { throw missing("DockAir Kubernetes cluster", name) }
        let inventory = try await runtime.inventory()
        let state = record.state(inventory)
        guard record.owned(inventory) else {
            throw conflict("refusing to start \(name): \(state); inspect \(record.id) manually")
        }
        try await runtime.checkCLI(record.root)
        if record.identity?.worker != nil {
            if state == "stopped", inventory.nodes[record.id]?.status == .stopped,
                inventory.nodes[record.workerID]?.status == .stopped
            {
                guard let originalIP = record.controlAddress else {
                    throw unsupported("two-node restart without a recorded control-plane address")
                }
                // Persist intent before booting. A retry can finish either side of the API wait.
                if record.recoveryAddresses == nil { record.recoveryAddresses = [originalIP] }
                records[name] = record
                try save(records)
                try await runtime.start(record.id)
                return (record, true)
            }
            guard inventory.nodes[record.id]?.status == .running else {
                throw unsupported("restarting only a stopped control plane while its worker is running")
            }
            if record.recoveryAddresses != nil {
                return (record, inventory.nodes[record.workerID]?.status == .stopped)
            }
            if state == "running", inventory.nodes[record.workerID]?.status == .running {
                return (record, false)
            }
            guard state == "degraded", inventory.nodes[record.workerID]?.status == .stopped else {
                throw conflict("the worker is not safely stopped; check dockair k8s status \(name)")
            }
            // Only recover a lost worker, never bootstrap it against an unavailable API server.
            let ready = try await runtime.kubectl(["get", "--raw=/readyz"], nil, record.id, record.root)
            let live = try await runtime.inventory()
            guard ready == Data("ok".utf8), record.owned(live), live.nodes[record.id]?.status == .running,
                live.nodes[record.workerID]?.status == .stopped
            else {
                throw conflict("control plane unavailable or cluster changed before worker startup")
            }
            try await runtime.start(record.workerID)
            return (record, true)
        }
        guard state != "running" else { return (record, false) }
        try await runtime.start(record.id)
        return (record, true)
    }

    /// Returns once the API server and cluster DNS answer, as Apple's `create` does.
    private func waitUntilReady(_ name: String, _ record: Record) async throws {
        let deadline = ContinuousClock.now + readyTimeout
        var pending = "API server"
        var repaired = false
        while true {
            var state = "running"
            var failure = ""
            do {
                let inventory = try await runtime.inventory()
                state = record.state(inventory)
                let ready = ["get", "--raw=/readyz"]
                if state == "running", let boot = inventory.nodes[record.id]?.started,
                    try await runtime.kubectl(ready, nil, record.id, record.root) == Data("ok".utf8)
                {
                    if record.identity?.worker != nil {
                        // The single-node fix below would send each worker to its own loopback.
                        pending = "worker"
                        guard let reason = try await workerPending(record, inventory) else { return }
                        pending = reason
                    } else {
                        pending = "cluster DNS"
                        if !repaired { try await repairServiceProxy(record) }
                        repaired = true
                        // The node's clock has a precision of one second. The other one is margin.
                        if try await answersDNS(record, since: boot - 2) { return }
                    }
                }
            } catch {
                // Requests fail while the node boots, and a busy service can miss one.
                try Task.checkCancellation()
                failure = " (\(error))"
            }
            guard state == "running" else { throw APIError(502, "\(name) stopped while starting (\(state))") }
            guard ContinuousClock.now < deadline else {
                throw APIError(504, "\(name) started, but its \(pending) was not ready in time\(failure)")
            }
            try await Task.sleep(for: .seconds(1))
        }
    }

    /// The node's address can change at each boot. Apple's entrypoint updates the node's files (upstream
    /// ClusterHelper.swift:131–163), but kube-proxy reads the API address from a ConfigMap, so Services
    /// and DNS would stay down. Only single-node clusters can use loopback.
    func repairServiceProxy(
        _ record: Record, server: String = "https://127.0.0.1:6443", allowedServers: [String]? = nil
    ) async throws {
        func kubectl(_ verb: String, _ kind: String, _ options: [String]) async throws -> Data {
            let object = [verb, kind, "kube-proxy", "--namespace=kube-system"]
            return try await runtime.kubectl(object + options, nil, record.id, record.root)
        }
        func patch(_ kind: String, _ change: JSON) async throws {
            let text = String(decoding: try change.data(), as: UTF8.self)
            _ = try await kubectl("patch", kind, ["--type=merge", "--patch=" + text])
        }
        let stored: Data
        do {
            stored = try await kubectl("get", "configmap", ["--output=json"])
        } catch let error as APIError where error.status == 404 && allowedServers == nil {
            return  // The single-node cluster uses another Service proxy.
        }
        let map = try JSON.decode(stored)
        let config = map["data"]["kubeconfig.conf"].string
        if let allowedServers {
            let entries = config.matches(of: /server: https:\/\/\S+/)
            guard entries.count == 1, let value = entries.first?.output,
                allowedServers.contains(where: { value == "server: " + $0 })
            else { throw conflict("unexpected kube-proxy API endpoint; refusing to overwrite it") }
        }
        let fixed = config.replacing(/server: https:\/\/\S+/, with: "server: " + server)
        if fixed != config {
            var change: JSON = ["data": ["kubeconfig.conf": .string(fixed)]]
            if allowedServers != nil {
                let version = map["metadata"]["resourceVersion"].string
                guard !version.isEmpty else { throw conflict("missing kube-proxy ConfigMap version") }
                change["metadata"]["resourceVersion"] = .string(version)
            }
            try await patch("configmap", change)
        }
        // Replaces the running pod the first time and changes nothing later, as `kubectl rollout restart`
        // would with a fixed time. So this call or the next `start` can repeat a restart that failed.
        let annotations: JSON = ["dockair/api-server": .string(server)]
        try await patch("daemonset", ["spec": ["template": ["metadata": ["annotations": annotations]]]])
    }

    /// A Node can stay Ready through a short outage. Require this boot, not just the old Ready bit.
    private func workerPending(_ record: Record, _ inventory: KubernetesRuntime.Inventory) async throws -> String? {
        let id = record.workerID
        guard let worker = inventory.nodes[id], worker.status == .running,
            let address = worker.address, let controlAddress = inventory.nodes[record.id]?.address
        else { return "worker network" }
        let query = ["get", "nodes", record.id, id, "--output=json"]
        let nodes = try JSON.decode(try await runtime.kubectl(query, nil, record.id, record.root))["items"].array
        guard let control = nodes.first(where: { $0["metadata"]["name"].string == record.id }),
            let node = nodes.first(where: { $0["metadata"]["name"].string == id })
        else { return "node registration" }
        let status = node["status"]
        guard status["conditions"].array.contains(where: { $0["type"] == "Ready" && $0["status"] == "True" }),
            status["addresses"].array.contains(where: {
                $0["type"] == "InternalIP" && $0["address"].string == address
            }),
            let reported = UUID(uuidString: status["nodeInfo"]["bootID"].string),
            try await runtime.bootID(id, record.root) == reported
        else { return "worker registration" }

        // Apple's stock kindnet installs these routes asynchronously. CoreDNS on the control
        // plane can be Ready long before a new worker pod can reach it (docs/VERIFICATION.md).
        func routed(from source: String, to peer: JSON, via gateway: String) async throws -> Bool {
            let subnet = peer["spec"]["podCIDR"].string
            guard !subnet.isEmpty else { return false }
            let routes = try await runtime.routes(source, record.root)
            return routes.contains { $0["dst"].string == subnet && $0["gateway"].string == gateway }
        }
        guard try await routed(from: id, to: control, via: controlAddress),
            try await routed(from: record.id, to: node, via: address)
        else { return "cross-node pod routing" }

        let pods = [
            "get", "pods", "--namespace=kube-system", "--selector=k8s-app in (kube-proxy,kube-dns)", "--output=json",
        ]
        let items = try JSON.decode(try await runtime.kubectl(pods, nil, record.id, record.root))["items"].array
        func ready(_ pod: JSON) -> Bool {
            let node = pod["spec"]["nodeName"].string
            guard record.nodeIDs.contains(node), let started = inventory.nodes[node]?.started else { return false }
            return readyPod(pod, since: started - 2)
        }
        let proxy = items.contains { pod in
            pod["metadata"]["labels"]["k8s-app"] == "kube-proxy" && pod["spec"]["nodeName"].string == id
                && ready(pod)
        }
        guard proxy else { return "worker Service proxy" }
        let dns = items.contains { $0["metadata"]["labels"]["k8s-app"] == "kube-dns" && ready($0) }
        return dns ? nil : "cluster DNS"
    }

    /// Until the kubelet reports, pods keep the status they had before the node stopped.
    private func answersDNS(_ record: Record, since boot: Date, allowMissing: Bool = true) async throws -> Bool {
        let query = ["get", "pods", "--namespace=kube-system", "--selector=k8s-app=kube-dns", "--output=json"]
        let pods = try JSON.decode(try await runtime.kubectl(query, nil, record.id, record.root))["items"].array
        return (allowMissing && pods.isEmpty) || pods.contains { readyPod($0, since: boot) }
    }

    private func readyPod(_ pod: JSON, since boot: Date) -> Bool {
        let status = pod["status"]
        let ready = status["conditions"].array.contains { $0["type"] == "Ready" && $0["status"] == "True" }
        let started = status["containerStatuses"].array.first?["state"]["running"]["startedAt"].string ?? ""
        guard pod["metadata"]["deletionTimestamp"] == .null, ready,
            let date = try? Date(started, strategy: .iso8601)
        else { return false }
        return date >= boot
    }

    private func delete(_ name: String) async throws -> String {
        var records = try load()
        guard let record = records[name] else { throw missing("DockAir Kubernetes cluster", name) }
        let inventory = try await runtime.inventory()
        let state = record.state(inventory)
        guard record.isolated == nil else {
            throw conflict("isolated job recorded; finish it or run dockair k8s isolated-clean \(name) first")
        }
        guard record.volumes?.isEmpty != false else {
            throw conflict("isolated volumes recorded; inspect dockair k8s isolated-volume list \(name) first")
        }
        guard state == "missing" || record.owned(inventory) else {
            throw conflict("refusing to delete \(name): \(state); inspect \(record.id) manually")
        }
        try await closeForwards(record)
        if state != "missing" {
            // Closing forwards can take 20 seconds. Check the entire deletion set again.
            guard record.owned(try await runtime.inventory()) else {
                throw conflict("cluster changed while closing forwards; refusing to delete \(name)")
            }
            // Apple tries to mutate KUBECONFIG during deletion. Use an absent, private path;
            // remove our actual file only after confirming both native objects are gone.
            let scratch = directory.appendingPathComponent(newID()).path
            defer { unlink(scratch) }
            try await runtime.invoke(["delete", "--name", record.id], scratch, record.root)
            let after = try await runtime.inventory()
            guard after.root == record.root && after.absent(record.id) else {
                throw conflict("could not verify deletion of \(record.id); keeping ownership record")
            }
        }
        guard unlink(config(record)) == 0 || errno == ENOENT else {
            throw invalid("could not remove private kubeconfig")
        }
        try forgetForwards(record)
        records.removeValue(forKey: name)
        try save(records)
        return state == "missing" ? "Removed stale record for \(name)" : "Deleted \(name)"
    }
}
