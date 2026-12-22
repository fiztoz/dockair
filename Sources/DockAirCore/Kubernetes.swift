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
    }

    struct Inventory: Sendable {
        let root: String
        var clusters: [String: Cluster] = [:]
        var nodes: [String: Node] = [:]

        // Apple's ClusterDelete also discovers workers by prefix, even if they
        // aren't in the stored configuration (ClusterHelper.swift:211–225).
        func hasWorkers(_ id: String) -> Bool {
            let prefix = ClusterConfiguration.workerNamePrefix(cluster: id)
            return nodes.keys.contains { $0.hasPrefix(prefix) } || clusters.keys.contains { $0.hasPrefix(prefix) }
        }

        func absent(_ id: String) -> Bool { clusters[id] == nil && nodes[id] == nil && !hasWorkers(id) }
    }

    var inventory: @Sendable () async throws -> Inventory
    var invoke: @Sendable ([String], String, String) async throws -> Void
    /// Runs the node's own kubectl as cluster administrator: arguments, input, native name, runtime root.
    var kubectl: @Sendable ([String], Data?, String, String) async throws -> Data
    /// Writes local images to an archive: names, archive path.
    var exportImages: @Sendable ([String], String) async throws -> [Image]
    /// Imports an archive into the node's containerd: archive, native name, runtime root.
    var importImages: @Sendable (FileHandle, String, String) async throws -> Void
    /// The ID of the image that Kubernetes would run: reference, native name, runtime root.
    var imageID: @Sendable (String, String, String) async throws -> String?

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
                let health = try await ClientHealthCheck.ping(timeout: .seconds(10))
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
                        address: item.networks.first?.ipv4Address.address.description)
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
            })
    }
}

/// Local aliases are never passed to the runtime. Persist the intent before
/// provisioning; an ambiguous result must not become permission to delete.
public struct Kubernetes: Sendable {
    public enum Action: Sendable {
        case create(String, cpus: Int64, memory: String)
        case list
        case status(String)
        case kubeconfig(String)
        case delete(String)
    }

    struct Identity: Codable, Equatable {
        let cluster: Date
        let node: Date
    }

    struct Record: Codable {
        let uuid: UUID
        let root: String
        var identity: Identity?
        var id: String { "dockair-k8s-" + uuid.uuidString.lowercased() }

        func current(_ inventory: KubernetesRuntime.Inventory) -> Identity? {
            guard inventory.root == root, let cluster = inventory.clusters[id], !cluster.shared, cluster.nodes == [id],
                let node = inventory.nodes[id], node.isCluster, !inventory.hasWorkers(id)
            else { return nil }
            return Identity(cluster: cluster.created, node: node.created)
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

    private func save(_ records: [String: Record]) throws {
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

    func prepare() throws {
        // Apple splits KUBECONFIG on ':'. Never let a path select a second file.
        guard !directory.path.contains(":"), !directory.path.contains(where: \.isNewline) else {
            throw invalid("Kubernetes data directory must not contain a colon or newline")
        }
        try privateDirectory(directory.path)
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
            defer { close(lock) }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                throw conflict("another dockair k8s operation is in progress")
            }
            return try await operation()
        }.value
    }

    /// Reads need no lock: records are replaced atomically, so `status` works during a long `create`.
    public func run(_ action: Action) async throws -> String {
        try prepare()
        switch action {
        case .create(let name, let cpus, let memory):
            let interrupted = Mutex(false)
            return try await withTaskCancellationHandler {
                try await exclusive {
                    try await create(name, cpus: cpus, memory: memory) { interrupted.withLock { $0 } }
                }
            } onCancel: {
                interrupted.withLock { $0 = true }
            }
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
            let forwards = try activeForwards(record).map { "\nForward: \($0)" }.joined()
            return """
                Name: \(name)
                Native name: \(record.id)
                State: \(record.state(inventory))
                Kubernetes: \(owned ? inventory.clusters[record.id]?.version ?? "unknown" : "unknown")
                Kubeconfig: \(owned && privateFile(config(record)) ? "available" : "unavailable")
                """ + forwards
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
        _ name: String, cpus: Int64, memory: String, interrupted: @Sendable () -> Bool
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
            let args = ["create", "--name", record.id, "--cpus", String(cpus), "--memory", memory]
            try await runtime.invoke(args, path, before.root)
            // A transient inventory failure here must not strand a cluster we just created.
            var identity: Identity?
            for attempt in 0..<3 {
                if let after = try? await runtime.inventory(), let found = record.current(after) {
                    identity = found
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
        return "Created \(name) (\(record.id))\nKubeconfig: \(path)"
    }

    private func delete(_ name: String) async throws -> String {
        var records = try load()
        guard let record = records[name] else { throw missing("DockAir Kubernetes cluster", name) }
        let inventory = try await runtime.inventory()
        let state = record.state(inventory)
        guard state == "missing" || record.owned(inventory) else {
            throw conflict("refusing to delete \(name): \(state); inspect \(record.id) manually")
        }
        try await closeForwards(record)
        if state != "missing" {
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
