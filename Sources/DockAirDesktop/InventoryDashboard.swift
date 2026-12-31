import AppKit
import SwiftUI

@MainActor
struct InventoryMenu: View {
    let fleet: Fleet
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let summary = fleet.summary, let date = fleet.checkedAt {
            Text("\(summary.running) of \(summary.total) running")
            Text("Checked \(date.formatted(date: .abbreviated, time: .standard))")
        } else {
            Text(fleet.problem == nil ? "Checking containers…" : "Inventory unavailable")
        }
        Divider()
        Button("Open DockAir") {
            openWindow(id: "main")
            NSApp.activate()
        }
        Button("Refresh") { Task { await fleet.refresh() } }.disabled(fleet.busy)
        Divider()
        Button("Quit DockAir") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

@MainActor
struct InventoryDashboard: View {
    let fleet: Fleet
    @State private var query = ""

    var body: some View {
        Group {
            if let summary = fleet.summary {
                if summary.total == 0 {
                    ContentUnavailableView(
                        "No containers", systemImage: "shippingbox",
                        description: Text("Containers you create with DockAir will appear here."))
                } else {
                    inventory(summary)
                }
            } else if let problem = fleet.problem {
                ContentUnavailableView {
                    Label("Inventory unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(problem).textSelection(.enabled)
                } actions: {
                    Button("Try Again") { Task { await fleet.refresh() } }.disabled(fleet.busy)
                }
            } else {
                ProgressView("Checking containers…")
            }
        }
        .navigationTitle("Overview")
    }

    private func inventory(_ summary: InventorySummary) -> some View {
        let matches = InventorySummary.matching(fleet.machines, query: query)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 22) {
                count("Containers", summary.total)
                Divider()
                count("Running", summary.running).foregroundStyle(.green)
                count("Stopped", summary.stopped)
                count("Other", summary.other)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(20)
            Divider()
            List(matches) { machine in
                Button {
                    fleet.selected = machine.id
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(machine.name).font(.headline)
                            Text(machine.image).foregroundStyle(.secondary).truncationMode(.middle)
                        }
                        Spacer()
                        Text(machine.id.prefix(12)).font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(machine.state.capitalized).frame(minWidth: 82, alignment: .trailing)
                        Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                    }
                    .lineLimit(1).padding(.vertical, 5).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(machine.status)
            }
            .overlay {
                if matches.isEmpty { ContentUnavailableView.search(text: query) }
            }
        }
        .inventorySearch(text: $query, prompt: "Name, image, or ID", available: fleet.actionError == nil)
    }

    private func count(_ title: LocalizedStringKey, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline).foregroundStyle(Color.secondary)
            Text(value, format: .number).font(.title.weight(.semibold)).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }
}
