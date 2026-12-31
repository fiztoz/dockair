import DockAirCore
import SwiftUI

extension Kubernetes.DashboardKind {
    fileprivate var title: String {
        switch self {
        case .persistentvolumes: "Persistent volumes"
        case .persistentvolumeclaims: "Volume claims"
        default: rawValue.capitalized
        }
    }
}

struct NamespaceSelection {
    var selected: String? = "default"
    private(set) var choices = ["default"]

    mutating func update(_ names: [String]) {
        choices = names
        if let selected, !names.contains(selected) { self.selected = nil }
    }
}

struct KubernetesBrowser: View {
    typealias Cluster = Kubernetes.DashboardCluster
    typealias Kind = Kubernetes.DashboardKind
    @State private var clusters: [Cluster] = []
    @State private var selected: String?
    @State private var kind = Kind.nodes
    @State private var namespace = NamespaceSelection()
    @State private var rows: [Kubernetes.DashboardRow] = []
    @State private var problem: String?
    @State private var report: String?
    @State private var busy = false
    @State private var pending: Cluster?
    @State private var logs: LogSnapshot?
    private struct LogSnapshot: Identifiable {
        let id = UUID()
        let title: String
        let text: String
    }
    private var current: Cluster? { clusters.first { $0.id == selected } }
    private func client() throws -> Kubernetes {
        let env = ProcessInfo.processInfo.environment
        let home = env["DOCKAIR_HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path + "/.dockair"
        let binary = env["DOCKAIR_CONTAINER"] ?? "/usr/local/bin/container"
        guard home.hasPrefix("/"), binary.hasPrefix("/") else {
            throw APIError(400, "Use absolute DockAir and Apple Container paths.")
        }
        return Kubernetes(directory: home, binary: binary)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !clusters.isEmpty {
                Picker("Cluster", selection: $selected) {
                    Text("Choose a cluster").tag(String?.none)
                    ForEach(clusters) { item in Text("\(item.name) · \(item.state)").tag(Optional(item.id)) }
                }
                .onChange(of: selected) {
                    namespace = NamespaceSelection()
                    report = nil
                    rows = []
                    problem = nil
                    Task { await reload() }
                }
            }
            if let current { controls(current) }
            if let report { Text(report).font(.callout).textSelection(.enabled) }
            if let problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
            if busy { ProgressView().controlSize(.small) }
            if let current, current.verified {
                inventory(current)
            } else if clusters.isEmpty && !busy && problem == nil {
                ContentUnavailableView(
                    "No DockAir clusters", systemImage: "network",
                    description: Text("Create one with dockair k8s create."))
            }
            Spacer(minLength: 0)
        }
        .padding(20).disabled(busy)
        .navigationTitle("Kubernetes")
        .toolbar {
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await discover() } }
                .keyboardShortcut("r").disabled(busy)
        }
        .task { await discover() }
        .alert(
            "Repair this cluster?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            presenting: pending
        ) { cluster in
            Button("Cancel", role: .cancel) {}
            Button("Repair") { Task { await doctor(cluster, repair: true) } }
        } message: { cluster in
            Text(
                "Start stopped nodes and repair networking for \(cluster.name) (\(cluster.id))? This can interrupt cluster traffic."
            )
        }
        .sheet(item: $logs) { entry in
            VStack(alignment: .leading, spacing: 12) {
                Text(entry.title).font(.headline)
                ScrollView {
                    Text(entry.text.isEmpty ? "No output" : entry.text).font(.body.monospaced()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button("Done") { logs = nil }.keyboardShortcut(.defaultAction)
            }.padding(20).frame(width: 640, height: 440)
        }
    }

    private func controls(_ cluster: Cluster) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Control plane: \(cluster.control)")
                if let worker = cluster.worker { Text("Worker: \(worker)") }
                Spacer()
                Button("Diagnose") { Task { await doctor(cluster, repair: false) } }
                Button("Repair…") { pending = cluster }
            }.disabled(!cluster.verified)
            Text(cluster.id).font(.caption.monospaced()).textSelection(.enabled)
            if let job = cluster.job { Text("Recorded isolated job: \(job)") }
            if !cluster.disks.isEmpty { Text("Recorded disks: \(cluster.disks.joined(separator: ", "))").lineLimit(3) }
            if !cluster.verified { Text("Ownership could not be verified. No cluster access permitted.") }
        }
    }

    private func inventory(_ cluster: Cluster) -> some View {
        VStack {
            HStack {
                Picker("Resource", selection: $kind) {
                    ForEach(Kind.allCases, id: \.self) { Text($0.title).tag($0) }
                }.onChange(of: kind) { Task { await reload() } }
                if kind.namespaced {
                    Picker("Namespace", selection: $namespace.selected) {
                        if namespace.selected == nil { Text("Choose a namespace").tag(String?.none) }
                        ForEach(namespace.choices, id: \.self) { Text($0).tag(Optional($0)) }
                    }.onChange(of: namespace.selected) {
                        if namespace.selected != nil { Task { await reload() } }
                    }
                }
            }
            List(rows) { row in
                HStack {
                    VStack(alignment: .leading) {
                        Text(row.name).fontWeight(.medium).textSelection(.enabled)
                        if !row.detail.isEmpty { Text(row.detail).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    Text(row.status)
                    if !row.containers.isEmpty {
                        Menu("Logs") {
                            ForEach(row.containers, id: \.self) { container in
                                Button(container) { Task { await readLogs(cluster, row, container) } }
                            }
                        }.fixedSize()
                    }
                }.padding(.vertical, 4)
            }.overlay {
                if !busy && problem == nil && rows.isEmpty { Text("No resources found").foregroundStyle(.secondary) }
            }
        }
    }

    private func discover() async {
        guard !busy else { return }
        busy = true
        rows = []
        report = nil
        problem = nil
        do {
            let fresh = try await client().dashboardClusters()
            clusters = fresh
            if current == nil { selected = nil }
        } catch {
            clusters = []
            problem = error.localizedDescription
        }
        busy = false
        if current != nil { await reload() }
    }

    private func reload() async {
        guard !busy, let cluster = current, cluster.verified else { return }
        busy = true
        defer { busy = false }
        rows = []
        problem = nil
        do {
            let api = try client()
            if kind.namespaced {
                let names = try await api.dashboardRows(cluster, kind: .namespaces).map(\.name)
                namespace.update(names)
                guard let selected = namespace.selected else { throw APIError(404, "Select an existing namespace.") }
                rows = try await api.dashboardRows(cluster, kind: kind, namespace: selected)
            } else {
                rows = try await api.dashboardRows(cluster, kind: kind)
            }
        } catch { problem = error.localizedDescription }
    }

    private func doctor(_ cluster: Cluster, repair: Bool) async {
        guard !busy, current?.id == cluster.id else { return }
        busy = true
        problem = nil
        report = nil
        do {
            report = try await client().dashboardDoctor(cluster, repair: repair)
        } catch { problem = error.localizedDescription }
        busy = false
        if repair {
            let result = report ?? problem
            await discover()
            if current?.id == cluster.id { report = result }
        }
    }

    private func readLogs(_ cluster: Cluster, _ row: Kubernetes.DashboardRow, _ container: String) async {
        guard !busy, current?.id == cluster.id else { return }
        busy = true
        defer { busy = false }
        problem = nil
        do {
            let text = try await client().dashboardLogs(cluster, pod: row, container: container)
            logs = LogSnapshot(title: "\(cluster.name) · \(row.namespace)/\(row.name) · \(container)", text: text)
        } catch { problem = error.localizedDescription }
    }
}
