import SwiftUI

private struct InspectorFields: View {
    let values: [String: String]
    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
            ForEach(values.keys.sorted(), id: \.self) { key in
                GridRow(alignment: .firstTextBaseline) {
                    Text(key).foregroundStyle(.secondary)
                    Text(values[key] ?? "").textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

struct ContainerInspection: View {
    let fleet: Fleet
    let machine: Machine
    @Environment(\.dismiss) private var dismiss
    @State private var facts: ContainerFacts?
    @State private var problem: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(machine.name).font(.title2.bold())
            ScrollView {
                if let facts {
                    InspectorFields(values: facts.fields)
                } else if let problem {
                    Text(problem)
                } else {
                    ProgressView()
                }
            }
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        }
        .padding(24).frame(width: 500, height: 380)
        .task {
            do { facts = try await fleet.inspect(machine) } catch { problem = error.localizedDescription }
        }
    }
}

struct ResourceBrowser: View {
    let kind: ResourceKind
    let fleet: Fleet
    private let catalog = ResourceCatalog()
    @State private var rows: [ResourceRow] = []
    @State private var snapshot: ResourceSnapshot?
    @State private var query = ""
    @State private var name = ""
    @State private var busy = false
    @State private var problem: String?
    @State private var pending: Change?
    private enum Change {
        case create(String)
        case tag(ResourceSnapshot, String)
        case remove(ResourceSnapshot)
        case connect(ResourceSnapshot, Machine)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                TextField(kind == .image ? "Repository:tag" : "New \(kind.rawValue) name", text: $name)
                    .textFieldStyle(.roundedBorder)
                Button(kind == .image ? "Pull…" : "Create…") { pending = .create(name) }
                    .disabled(name.isEmpty)
                if kind == .image, let snapshot {
                    Button("Tag Selected…") { pending = .tag(snapshot, name) }.disabled(name.isEmpty)
                }
                if busy { ProgressView().controlSize(.small) }
            }.padding()
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red).padding(.horizontal)
            }
            Divider()
            inventory
            if let snapshot {
                Divider()
                inspector(snapshot)
            }
        }
        .disabled(busy)
        .navigationTitle(kind.title)
        .inventorySearch(text: $query, prompt: "Name or ID", available: pending == nil && fleet.actionError == nil)
        .toolbar {
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } }
                .keyboardShortcut("r").disabled(busy)
        }
        .task { await load() }
        .alert(
            "Confirm \(kind.rawValue) change",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending
        ) { change in
            Button("Cancel", role: .cancel) {}
            if case .remove = change {
                Button("Remove", role: .destructive) { Task { await load(change) } }
            } else {
                Button("Continue") { Task { await load(change) } }
            }
        } message: { change in
            switch change {
            case .create(let value):
                Text(
                    kind == .image
                        ? "Pull \(value)? This may replace a local tag." : "Create \(kind.rawValue) \(value)?")
            case .tag(let source, let value): Text("Tag \(source.row.id) as \(value)? This may replace a local tag.")
            case .connect(let network, let machine):
                Text(
                    "Connect \(machine.name) (\(machine.id)) to \(network.row.name) (\(network.row.id))? Disconnect requires recreating the container."
                )
            case .remove(let target):
                Text(
                    "Remove \(target.row.name) (\(target.row.id))? \(kind == .volume ? "All volume data will be permanently deleted." : "This cannot be undone.")"
                )
            }
        }
    }

    private var inventory: some View {
        let filtered = rows.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)
                || $0.id.localizedCaseInsensitiveContains(query)
        }
        return List(filtered) { row in
            Button {
                Task { await inspect(row) }
            } label: {
                HStack {
                    Image(systemName: kind.symbol).foregroundStyle(.secondary)
                    Text(row.name).fontWeight(.medium).truncationMode(.middle)
                    Spacer()
                    Text(row.summary).foregroundStyle(.secondary)
                    if kind != .volume {
                        Text(row.id.replacingOccurrences(of: "sha256:", with: "").prefix(12)).font(
                            .caption.monospaced())
                    }
                    Image(systemName: snapshot?.row == row ? "checkmark.circle.fill" : "info.circle").foregroundStyle(
                        Color.accentColor)
                }.lineLimit(1).padding(.vertical, 5).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHint("Inspect")
        }.overlay {
            if !busy && problem == nil && filtered.isEmpty {
                if query.isEmpty {
                    ContentUnavailableView("No \(kind.title.lowercased())", systemImage: kind.symbol)
                } else {
                    ContentUnavailableView.search(text: query)
                }
            }
        }
    }

    private func inspector(_ item: ResourceSnapshot) -> some View {
        VStack(alignment: .leading) {
            HStack {
                Text(item.row.name).font(.headline).lineLimit(1)
                Spacer()
                if item.connectable {
                    Menu("Connect…") {
                        ForEach(fleet.machines.filter { $0.state == "created" }) { machine in
                            Button(machine.name) { pending = .connect(item, machine) }
                        }
                    }.disabled(!fleet.machines.contains { $0.state == "created" })
                }
                if item.removable {
                    Button("Remove…", role: .destructive) { pending = .remove(item) }
                }
                Button("Close", systemImage: "xmark.circle") { snapshot = nil }.labelStyle(.iconOnly)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(item.row.id).font(.caption.monospaced()).textSelection(.enabled)
                    InspectorFields(values: item.fields)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 175)
        }.padding()
    }

    private func inspect(_ row: ResourceRow) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        problem = nil
        snapshot = nil
        do { snapshot = try await catalog.inspect(row) } catch { problem = error.localizedDescription }
    }

    private func load(_ change: Change? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        snapshot = nil
        problem = nil
        rows = []
        do {
            switch change {
            case .create(let value): try await catalog.create(kind, name: value)
            case .tag(let source, let value): try await catalog.tag(source, as: value)
            case .remove(let target): try await catalog.remove(target)
            case .connect(let network, let machine): try await catalog.connect(network, to: machine)
            case nil: break
            }
            if change != nil { name = "" }
        } catch { problem = "\(error.localizedDescription) Check the current inventory before trying again." }
        do { rows = try await catalog.list(kind) } catch { problem = problem ?? error.localizedDescription }
    }
}
