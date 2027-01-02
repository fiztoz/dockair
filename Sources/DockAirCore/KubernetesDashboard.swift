import Darwin
import Foundation

extension Kubernetes {
    public struct DashboardCluster: Sendable, Identifiable {
        public let id: String
        public let name: String
        public let state: String
        public let control: String
        public let worker: String?
        public let job: String?
        public let disks: [String]
        public let verified: Bool
        fileprivate let root: String
        fileprivate let identity: Identity?

        func verify(_ record: Record) throws {
            guard verified, id == record.id, identity == record.identity, root == record.root else {
                throw conflict("Cluster identity changed. Refresh and select the cluster again.")
            }
        }
    }

    public func dashboardClusters() async throws -> [DashboardCluster] {
        var info = stat()
        if lstat(directory.path, &info) != 0 && errno == ENOENT { return [] }
        try prepare(readOnly: true)
        let records = try load()
        guard !records.isEmpty else { return [] }
        let live = try await runtime.inventory()
        var ids = Set<String>()
        return try records.sorted { $0.key < $1.key }.map { name, record in
            guard ids.insert(record.id).inserted else { throw conflict("Duplicate cluster identity.") }
            let verified = record.owned(live)
            func status(_ id: String) -> String {
                guard verified, let node = live.nodes[id] else { return "unverified" }
                return node.status == .running ? "running" : "not running"
            }
            return DashboardCluster(
                id: record.id, name: name, state: record.state(live), control: status(record.id),
                worker: record.identity?.worker == nil ? nil : status(record.workerID),
                job: record.isolated?.name, disks: record.volumes?.keys.sorted() ?? [], verified: verified,
                root: record.root, identity: record.identity)
        }
    }

    public func dashboardDoctor(_ cluster: DashboardCluster, repair: Bool = false) async throws -> String {
        try prepare(readOnly: true)
        let saved = try record(cluster.name)
        try cluster.verify(saved)
        if repair {
            let (started, _) = try await recover(cluster.name, expected: cluster)
            return try await diagnose(cluster.name, started)
        }
        return try await diagnose(cluster.name, saved)
    }

    public enum DashboardKind: String, CaseIterable, Sendable {
        case nodes, namespaces, pods, deployments, services, persistentvolumes, persistentvolumeclaims
        public var namespaced: Bool {
            switch self {
            case .nodes, .namespaces, .persistentvolumes: false
            default: true
            }
        }
        var object: String {
            switch self {
            case .nodes: "Node"
            case .namespaces: "Namespace"
            case .pods: "Pod"
            case .deployments: "Deployment"
            case .services: "Service"
            case .persistentvolumes: "PersistentVolume"
            case .persistentvolumeclaims: "PersistentVolumeClaim"
            }
        }
    }

    public struct DashboardRow: Sendable, Identifiable {
        public let id: UUID
        public let name: String
        public let status: String
        public let detail: String
        public let containers: [String]
        public let namespace: String
        fileprivate let clusterID: String

        static func label(_ name: String) -> Bool {
            name.utf8.count <= 63 && name.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]*[a-z0-9])?/) != nil
        }

        static func parse(_ data: Data, kind: DashboardKind, namespace: String, clusterID: String = "") throws -> [Self]
        {
            let list = try JSON.decode(data)
            guard ["List", kind.object + "List"].contains(list["kind"].string), case .array(let items) = list["items"]
            else {
                throw APIError(502, "Invalid Kubernetes inventory.")
            }
            var ids = Set<UUID>()
            var names = Set<String>()
            return try items.map { item in
                let metadata = item["metadata"]
                let name = metadata["name"].string
                let scope = metadata["namespace"].string
                guard item["kind"].string == kind.object, let uid = UUID(uuidString: metadata["uid"].string),
                    ids.insert(uid).inserted, names.insert(name).inserted, !name.isEmpty,
                    scope == (kind.namespaced ? namespace : ""), !kind.namespaced || label(namespace)
                else { throw APIError(502, "Unexpected Kubernetes object or namespace.") }
                let spec = item["spec"]
                let status = item["status"]
                var summary = status["phase"].string
                var detail = ""
                var containers: [String] = []
                switch kind {
                case .nodes:
                    let ready = status["conditions"].array.first { $0["type"] == "Ready" }
                    summary = ready?["status"] == "True" ? "Ready" : "Not ready"
                    detail = status["nodeInfo"]["kubeletVersion"].string
                case .pods:
                    containers = spec["containers"].array.map { $0["name"].string }
                    guard !containers.isEmpty, containers.allSatisfy(label), Set(containers).count == containers.count,
                        name.utf8.count <= 253,
                        // Kubernetes bounds the full Pod subdomain, not each mirror Pod name component.
                        name.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*/)
                            != nil
                    else { throw APIError(502, "Invalid Pod or container name.") }
                    detail = spec["nodeName"].string
                    if spec["schedulerName"] == "dockair-isolated" {
                        containers = []
                        detail = "Isolated job · use isolated-logs"
                    }
                case .deployments:
                    summary = "\(status["readyReplicas"].int)/\(spec["replicas"].int) ready"
                case .services:
                    summary = spec["type"].string
                    detail = spec["ports"].array.map { "\($0["port"].int)/\($0["protocol"].string)" }.joined(
                        separator: ", ")
                case .persistentvolumes: detail = spec["capacity"]["storage"].string
                case .persistentvolumeclaims: detail = spec["volumeName"].string
                case .namespaces: break
                }
                if metadata["deletionTimestamp"] != .null {
                    summary = "Terminating"
                    containers = []
                }
                return Self(
                    id: uid, name: name, status: summary.isEmpty ? "Unknown" : summary, detail: detail,
                    containers: containers, namespace: scope, clusterID: clusterID)
            }.sorted { $0.name < $1.name }
        }
    }

    private func checkDashboard(_ cluster: DashboardCluster) async throws {
        try Task.checkCancellation()
        try prepare(readOnly: true)
        let live = try await runtime.inventory()
        let current = try record(cluster.name)
        try cluster.verify(current)
        guard current.owned(live), live.nodes[current.id]?.status == .running else {
            throw conflict("Cannot verify the running control plane. Refresh or run diagnostics.")
        }
    }

    public func dashboardRows(_ cluster: DashboardCluster, kind: DashboardKind, namespace: String = "default")
        async throws -> [DashboardRow]
    {
        guard !kind.namespaced || DashboardRow.label(namespace) else { throw invalid("Invalid namespace.") }
        var args = ["get", kind.rawValue, "-o", "json"]
        if kind.namespaced { args += ["-n", namespace] }
        try await checkDashboard(cluster)
        let data = try await runtime.kubectl(args, nil, cluster.id, cluster.root)
        try await checkDashboard(cluster)
        return try DashboardRow.parse(data, kind: kind, namespace: namespace, clusterID: cluster.id)
    }

    public func dashboardLogs(_ cluster: DashboardCluster, pod: DashboardRow, container: String) async throws -> String
    {
        guard pod.clusterID == cluster.id, pod.containers.contains(container) else {
            throw conflict("Select a current Pod container.")
        }
        func verifyPod() async throws {
            try await checkDashboard(cluster)
            let args = ["get", "pod", pod.name, "-n", pod.namespace, "-o", "json"]
            let current = try JSON.decode(await runtime.kubectl(args, nil, cluster.id, cluster.root))
            let metadata = current["metadata"]
            guard current["kind"] == "Pod", metadata["name"].string == pod.name,
                metadata["namespace"].string == pod.namespace, metadata["deletionTimestamp"] == .null,
                UUID(uuidString: metadata["uid"].string) == pod.id,
                current["spec"]["containers"].array.contains(where: { $0["name"].string == container })
            else { throw conflict("The Pod changed. Refresh and select it again.") }
        }
        try await verifyPod()
        let args = ["logs", pod.name, "-n", pod.namespace, "-c", container, "--tail=200", "--limit-bytes=262144"]
        let data = try await runtime.kubectl(args, nil, cluster.id, cluster.root)
        try await verifyPod()
        try await checkDashboard(cluster)
        return String(decoding: data.suffix(256 * 1024), as: UTF8.self)
    }
}
