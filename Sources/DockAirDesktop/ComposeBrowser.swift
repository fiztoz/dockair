import SwiftUI

struct ComposeBrowser: View {
    let fleet: Fleet
    let select: (String) -> Void
    @State private var projects: [ComposeProject]?
    @State private var problem: String?
    @State private var failure: String?
    @State private var pending: ComposeProject.Plan?
    @State private var version = 0
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let failure {
                HStack {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    Spacer()
                    Button("Dismiss") { self.failure = nil }
                }.padding()
            }
            content
        }
        .navigationTitle("Compose")
        .inventorySearch(text: $query, prompt: "Project name", available: pending == nil && fleet.actionError == nil)
        .toolbar {
            if fleet.busy { ProgressView().controlSize(.small) }
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
                .keyboardShortcut("r").disabled(fleet.busy)
        }
        .task {
            while !Task.isCancelled {
                if !fleet.busy && pending == nil { await refresh() }
                do { try await Task.sleep(for: .seconds(5)) } catch { break }
            }
        }
        .sheet(item: $pending) { plan in
            confirmation(plan)
        }
    }

    @ViewBuilder private var content: some View {
        if let problem {
            ContentUnavailableView(
                "Compose inventory unavailable", systemImage: "exclamationmark.triangle", description: Text(problem))
        } else if let projects {
            let visible = projects.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
            if projects.isEmpty {
                ContentUnavailableView(
                    "No Compose projects", systemImage: "square.3.layers.3d",
                    description: Text("Existing service containers appear here. One-off runs are excluded."))
            } else if visible.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                List(visible) { project in
                    Section {
                        ForEach(project.services, id: \.self) { service in
                            serviceView(project, service: service)
                        }
                    } header: {
                        HStack {
                            Text(project.name).font(.title3.bold())
                            Text("\(project.running) of \(project.members.count) running").foregroundStyle(.secondary)
                            Spacer()
                            if let reason = project.readOnlyReason {
                                Label("Read-only: \(reason)", systemImage: "lock")
                                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                            } else {
                                actions(project, service: nil)
                            }
                        }.padding(.vertical, 6)
                    }
                }.disabled(fleet.busy)
            }
        } else {
            ProgressView("Checking projects…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func serviceView(_ project: ComposeProject, service: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(service.isEmpty ? "Unknown service" : service).font(.headline)
                Spacer()
                if project.manageable { actions(project, service: service) }
            }
            ForEach(project.members.filter { $0.service == service }) { member in
                Button {
                    select(member.id)
                } label: {
                    HStack {
                        Text(member.name).lineLimit(1)
                        Spacer()
                        Text(member.state.capitalized).foregroundStyle(.secondary)
                        if !member.health.isEmpty {
                            Text(member.health.capitalized).foregroundStyle(
                                member.health == "unhealthy" ? Color.red : Color.secondary)
                        }
                        Text(member.id.prefix(12)).font(.caption.monospaced()).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help("Open container details, logs and shell")
            }
        }.padding(.vertical, 6)
    }

    private func actions(_ project: ComposeProject, service: String?) -> some View {
        Menu(service == nil ? "Project" : "Service") {
            ForEach([Fleet.Action.start, .stop, .restart, .remove], id: \.rawValue) { action in
                let plan = ComposeProject.Plan(project, action: action, service: service)
                Button("\(action.verb)…", role: action == .remove ? .destructive : nil) { pending = plan }
                    .disabled(plan == nil)
            }
        }.fixedSize()
    }

    private func confirmation(_ plan: ComposeProject.Plan) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("\(plan.action.verb) containers in \(plan.project.name)?").font(.title2.bold())
            Text(
                "Only the listed containers will change, one at a time. Compose files and dependency order are not used."
            )
            if plan.action == .remove {
                Text("This permanently deletes the writable layers. Volumes and networks are retained.")
                    .foregroundStyle(.red)
            }
            List(plan.targets) { target in
                VStack(alignment: .leading) {
                    Text("\(target.service) · \(target.name) · \(target.state)")
                    Text(target.id).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { pending = nil }.keyboardShortcut(.cancelAction)
                Button(plan.action.verb, role: plan.action == .remove ? .destructive : nil) {
                    pending = nil
                    version += 1
                    failure = nil
                    Task {
                        do { try await fleet.apply(plan) } catch { failure = error.localizedDescription }
                        await refresh()
                        await fleet.refresh()
                    }
                }
            }
        }.padding(24).frame(width: 560, height: 400)
    }

    private func refresh() async {
        version += 1
        let ticket = version
        do {
            let result = try await fleet.projects()
            guard version == ticket, !Task.isCancelled else { return }
            projects = result
            problem = nil
        } catch {
            guard version == ticket, !Task.isCancelled else { return }
            projects = nil
            problem = error.localizedDescription
        }
    }
}
