import SwiftUI

struct ConsolePane: View {
    let fleet: Fleet
    let machine: Machine
    @State private var command = ""
    @State private var problem: String?
    @State private var confirmShell = false
    @State private var scroll = true
    private var console: Console { fleet.console }
    private var display: String { console.mode == nil ? fleet.logs : console.text }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(console.mode == .shell ? "Terminal" : "Logs").font(.headline)
                Text(console.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                if console.mode == nil {
                    Button("Follow", systemImage: "waveform") { open(.logs) }
                        .disabled(!machine.running || fleet.busy)
                    Button("Open Shell…", systemImage: "terminal") { confirmShell = true }
                        .disabled(!machine.running || fleet.busy)
                } else {
                    Toggle("Auto-scroll", isOn: $scroll).toggleStyle(.checkbox)
                    if console.active {
                        Button(console.mode == .shell ? "Disconnect" : "Stop Following") { console.stop() }
                    }
                    Button("Snapshot") {
                        console.reset()
                        Task { await fleet.refresh() }
                    }
                }
            }
            if console.truncated { Text("Showing the last 256 KiB").font(.caption).foregroundStyle(.secondary) }
            ScrollViewReader { proxy in
                ScrollView {
                    Text(display.isEmpty ? (console.mode == nil ? "No logs yet." : "") : display)
                        .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    Color.clear.frame(height: 1).id("end")
                }
                .onChange(of: console.text) { if scroll { proxy.scrollTo("end", anchor: .bottom) } }
            }
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityLabel("Console for \(machine.name)")
            if console.interactive {
                HStack {
                    TextField("Command in \(machine.name) — no secrets", text: $command)
                        .font(.body.monospaced()).autocorrectionDisabled().onSubmit(send)
                    Button("Send", action: send)
                    Button("Ctrl-C") { attempt { try console.interrupt() } }
                    Button("Ctrl-D") { attempt { try console.eof() } }
                }
            }
            if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .alert("Open a shell in \(machine.name)?", isPresented: $confirmShell) {
            Button("Open Shell") { open(.shell) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Run /bin/sh in \(machine.id). Commands can modify the container and its mounts. Input is visible. Use exit to end the shell."
            )
        }
        .onChange(of: console.interactive) { if !console.interactive { command = "" } }
    }

    private func open(_ mode: Console.Mode) {
        problem = nil
        scroll = true
        fleet.open(mode, for: machine, stream: DesktopClient().stream)
    }

    private func send() {
        attempt {
            try console.send(line: command)
            command = ""
        }
    }

    private func attempt(_ operation: () throws -> Void) {
        do {
            try operation()
            problem = nil
        } catch { problem = error.localizedDescription }
    }
}
