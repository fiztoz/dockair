import AppKit
import Charts
import DockAirCore
import SwiftUI

@main
@MainActor
struct DockAirDesktopApp: App {
    @State private var fleet = Fleet()
    @State private var search = InventorySearchRequest()
    var body: some Scene {
        Window("DockAir", id: "main") { ContentView(fleet: fleet).environment(search) }
            .defaultSize(width: 1120, height: 760)
            .commands { InventorySearchCommands(request: search) }
        MenuBarExtra("DockAir", systemImage: "shippingbox") {
            InventoryMenu(fleet: fleet)
        }
    }
}

@MainActor
struct ContentView: View {
    @Bindable var fleet: Fleet
    @State private var section: ResourceKind?
    @State private var workspace: String?
    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .frame(minWidth: 880, minHeight: 600)
        .task(id: fleet.selected) { await fleet.watch() }
        .onDisappear { fleet.console.reset() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            fleet.console.reset()
        }
        .toolbar {
            if section == nil && workspace == nil {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await fleet.refresh() } }
                    .keyboardShortcut("r").disabled(fleet.busy)
            }
        }
        .alert(
            "Container action failed",
            isPresented: Binding(get: { fleet.actionError != nil }, set: { if !$0 { fleet.actionError = nil } })
        ) {
            Button("OK") { fleet.actionError = nil }
        } message: {
            Text(fleet.actionError ?? "")
        }
    }
    private var sidebar: some View {
        List(selection: route) {
            Label("Overview", systemImage: "square.grid.2x2").tag("overview")
            Label("Compose", systemImage: "square.3.layers.3d").tag("compose")
            Label("Kubernetes", systemImage: "point.3.connected.trianglepath.dotted").tag("kubernetes")
            ForEach(ResourceKind.allCases) { kind in
                Label(kind.title, systemImage: kind.symbol).tag(kind.rawValue)
            }
            Section("Containers") {
                if let status = fleet.sidebarStatus {
                    Label(status, systemImage: fleet.problem == nil ? "shippingbox" : "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .selectionDisabled()
                }
                ForEach(fleet.machines) { machine in
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(machine.name).fontWeight(.medium).lineLimit(1)
                            Text(machine.image).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    } icon: {
                        Image(systemName: machine.running ? "play.circle.fill" : "circle")
                            .foregroundStyle(machine.running ? Color.green : Color.secondary)
                    }
                    .tag(machine.id)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(machine.name), \(machine.state), \(machine.status)")
                }
            }
        }
        .navigationTitle("DockAir")
        .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 360)
    }

    // Container IDs are full hex strings; the overview route cannot alias one.
    private var route: Binding<String?> {
        Binding(
            get: { workspace ?? section?.rawValue ?? fleet.selected ?? "overview" },
            set: { value in
                guard !fleet.busy else { return }
                workspace = value == "compose" || value == "kubernetes" ? value : nil
                section = value.flatMap(ResourceKind.init(rawValue:))
                fleet.selected = workspace != nil || section != nil || value == "overview" ? nil : value
            })
    }

    @ViewBuilder private var detail: some View {
        if workspace == "kubernetes" {
            KubernetesBrowser()
        } else if workspace == "compose" {
            ComposeBrowser(fleet: fleet) { route.wrappedValue = $0 }
        } else if let section {
            ResourceBrowser(kind: section, fleet: fleet).id(section)
        } else if let machine = fleet.current {
            MachineDetail(fleet: fleet, machine: machine).id(machine.id)
        } else {
            InventoryDashboard(fleet: fleet)
        }
    }
}

@MainActor
struct MachineDetail: View {
    let fleet: Fleet
    let machine: Machine
    @State private var pendingAction: PendingAction?
    @State private var inspecting = false
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if let problem = fleet.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.red).padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityLabel("Error: \(problem)")
            }
            HStack(alignment: .top, spacing: 16) {
                MetricChart(title: "CPU", unit: "%", samples: fleet.samples, value: \.cpu)
                MetricChart(title: "Memory", unit: "MiB", samples: fleet.samples, value: \.memory)
            }
            ConsolePane(fleet: fleet, machine: machine)
        }
        .padding(20)
        .navigationTitle(machine.name)
        .alert(
            pendingAction.map { "\($0.action.verb) container?" } ?? "Confirm", isPresented: confirmationPresented,
            presenting: pendingAction
        ) { pending in
            Button(pending.action.verb, role: pending.action == .start ? nil : .destructive) {
                pendingAction = nil
                Task { await fleet.change(pending.machine, action: pending.action) }
            }
            Button("Cancel", role: .cancel) { pendingAction = nil }
        } message: { pending in
            Text(
                "\(pending.action.verb) \(pending.machine.name) (\(pending.machine.id))?\(pending.action == .remove ? " This deletes its writable layer, not its volumes." : "")"
            )
        }
        .sheet(isPresented: $inspecting) { ContainerInspection(fleet: fleet, machine: machine) }
    }
    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(machine.name).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(machine.image).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                Text("\(machine.state.capitalized) · \(machine.status)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(machine.running ? Color.green : Color.secondary)
                Text(machine.id).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer(minLength: 12)
            if fleet.busy { ProgressView().controlSize(.small).accessibilityLabel("Updating") }
            startStopButton
            // Keep the title visible: SwiftPM stamps SDK 26.0, and macOS 27 then hides icon-only menus from Accessibility.
            Menu("Actions", systemImage: "ellipsis.circle") {
                Button("Inspect…") { inspecting = true }
                if machine.running {
                    Button("Restart…") { pendingAction = PendingAction(machine: machine, action: .restart) }
                } else if machine.controllable {
                    Button("Remove…", role: .destructive) {
                        pendingAction = PendingAction(machine: machine, action: .remove)
                    }
                }
            }.fixedSize().disabled(fleet.busy)
            if orchardInstalled {
                Button("View in Orchard", systemImage: "arrow.up.forward.app") {
                    Task {
                        do {
                            let inventory = try await NativeRuntime().containers()
                            guard fleet.current?.id == machine.id else { return }
                            let link = try machine.orchardLink(in: inventory)
                            _ = try await NSWorkspace.shared.open(
                                [link], withApplicationAt: orchardURL, configuration: .init())
                        } catch { NSApp.presentError(error) }
                    }
                }
                .help("Show this Apple container in Orchard")
            }
        }
    }
    private var startStopButton: some View {
        let action: Fleet.Action = machine.running ? .stop : .start
        return Button(action.verb, systemImage: machine.running ? "stop.fill" : "play.fill") {
            pendingAction = PendingAction(machine: machine, action: action)
        }
        .buttonStyle(.borderedProminent).tint(machine.running ? Color.red : Color.accentColor)
        .disabled(fleet.busy || !machine.controllable).accessibilityLabel("\(action.verb) \(machine.name)")
    }
    private var orchardURL: URL { URL(fileURLWithPath: "/Applications/Orchard.app", isDirectory: true) }
    private var orchardInstalled: Bool { FileManager.default.fileExists(atPath: orchardURL.path) }
    private var confirmationPresented: Binding<Bool> {
        Binding(get: { pendingAction != nil }, set: { if !$0 { pendingAction = nil } })
    }

}
private struct PendingAction {
    let machine: Machine
    let action: Fleet.Action
}
private struct MetricChart: View {
    let title: String
    let unit: String
    let samples: [Sample]
    let value: KeyPath<Sample, Double>
    var domain: ClosedRange<Double>? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.headline)
                Spacer()
                if let last = samples.last {
                    Text("\(last[keyPath: value], specifier: "%.1f") \(unit)").font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if samples.isEmpty {
                Text("Waiting for samples…").font(.callout).foregroundStyle(.secondary).frame(
                    maxWidth: .infinity, minHeight: 140)
            } else {
                Chart(samples) { (sample: Sample) in
                    AreaMark(x: .value("Time", sample.time), y: .value(title, sample[keyPath: value])).foregroundStyle(
                        Color.accentColor.opacity(0.15))
                    LineMark(x: .value("Time", sample.time), y: .value(title, sample[keyPath: value])).foregroundStyle(
                        Color.accentColor
                    ).lineStyle(StrokeStyle(lineWidth: 2))
                }
                .chartYAxisLabel(unit).chartYScale(
                    domain: domain ?? (0...max(1, (samples.map { $0[keyPath: value] }.max() ?? 1) * 1.1))
                ).frame(height: 140).accessibilityLabel("\(title) usage")
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }
}
