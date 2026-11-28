import Foundation
import Testing

@testable import DockAirCore

private func terminalModel(_ options: [String: JSON]) -> JSON {
    var service: JSON = ["image": "alpine", "network_mode": "none"]
    for (key, value) in options { service[key] = value }
    return ["name": "terminal", "services": ["app": service]]
}

@Test func composeTerminalServiceSettingsReachInspectAndReconcileIndependently() async throws {
    try await withComposeRecreationFixture { _, _, _, _, socket in
        func up(_ options: [String: JSON]) async throws -> JSON {
            let project = try ComposeProject(config: terminalModel(options).data())
            let engine = ComposeOrchestrator(project: project, socket: socket)
            try await engine.run(.up(wait: true))
            let inspect = try await engine.request("/containers/terminal-app-1/json")
            let config = inspect["Config"]
            #expect(config["OpenStdin"] == .bool(options["stdin_open"] == true))
            #expect(config["Tty"] == .bool(options["tty"] == true))
            #expect(config["AttachStdin"] == false && config["StdinOnce"] == false)
            #expect(config["AttachStdout"] == true && config["AttachStderr"] == true)
            return inspect["Id"]
        }
        let original = try await up([:])
        #expect(try await up(["tty": false, "stdin_open": false]) == original)
        let ttyOnly = try await up(["tty": true])
        #expect(ttyOnly != original)
        let both = try await up(["tty": true, "stdin_open": true])
        #expect(both != ttyOnly)
        #expect(try await up(["stdin_open": true, "tty": true]) == both)
        let stdinOnly = try await up(["stdin_open": true])
        #expect(stdinOnly != both)
        #expect(try await up([:]) != stdinOnly)
    }
}

@Test func composeTerminalOneOffOptionsOverrideTheServiceInBothDirections() throws {
    for tty in [false, true] {
        for interactive in [false, true] {
            let model = terminalModel(["stdin_open": .bool(!interactive), "tty": .bool(!tty)])
            let project = try ComposeProject(config: model.data())
            var run = ComposeRunOptions()
            run.tty = tty
            run.interactive = interactive
            let config = try ComposeOneOff(project: project, service: project.services[0], options: run).config
            #expect(config["Tty"] == .bool(tty))
            #expect(config["OpenStdin"] == .bool(interactive))
            #expect(config["AttachStdin"] == .bool(interactive) && config["StdinOnce"] == .bool(interactive))
            #expect(config["AttachStdout"] == true && config["AttachStderr"] == true)
        }
    }
}

@Test func composeTerminalSettingsAreTypedAndPodServicesRejectActiveRequests() throws {
    for key in ["stdin_open", "tty"] {
        let malformed = terminalModel([key: "true"])
        #expect(throws: APIError.self) { try ComposeProject(config: malformed.data()) }
        for enabled in [false, true] {
            var model = terminalModel([key: .bool(enabled)])
            model["services"]["sidecar"] = ["image": "alpine", "network_mode": "service:app"]
            let data = try model.data()
            if enabled {
                let error = unsupported("Compose pod service app option " + key)
                for parse in [
                    { _ = try ComposeProject(config: data, enginePodProject: "terminal") },
                    { _ = try ComposePodPlan(config: data, cpus: 1, memoryMiB: 256) },
                ] {
                    do {
                        try parse()
                        Issue.record("Pod accepted service option \(key)")
                    } catch let e as APIError {
                        #expect(e.status == error.status && e.message == error.message)
                    }
                }
            } else {
                _ = try ComposeProject(config: data, enginePodProject: "terminal")
                _ = try ComposePodPlan(config: data, cpus: 1, memoryMiB: 256)
            }
        }
    }
}
