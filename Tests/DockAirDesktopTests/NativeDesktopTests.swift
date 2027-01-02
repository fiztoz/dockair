import DockAirCore
import Foundation
import Testing

@testable import DockAirDesktop

/// Drive the real desktop model without starting a GUI or connecting to the installed gateway.
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_DESKTOP"] == "1"))
func nativeDesktopFleet() async throws {
    let binary = try #require(ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"])
    let directory = "/private/tmp/da-ui-" + UUID().uuidString.lowercased()
    try FileManager.default.createDirectory(
        atPath: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime, containerBinary: binary)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let client = DesktopClient(environment: [
        "DOCKAIR_HOME": directory, "HOME": directory,
        "DOCKAIR_DOCKER": try executablePath("docker"), "DOCKER_CONTEXT": "unused",
    ])
    let fleet = Fleet(request: client.run)
    defer { fleet.console.reset() }
    do {
        let id = String(
            decoding: try await client.run([
                "run", "-d", "--pull", "never", "--network", "none", "--memory", "256m", "--cpus", "1",
                "docker.io/library/python:3.12-alpine", "/bin/sh", "-c",
                "echo desktop-probe; while [ ! -f /tmp/emit ]; do sleep 0.1; done; echo desktop-live; exec sleep 90",
            ]), as: UTF8.self
        )
        .trimmingCharacters(in: .whitespacesAndNewlines)
        await fleet.refresh()
        #expect(fleet.current == nil && fleet.summary?.running == 1)
        fleet.selected = id
        await fleet.refresh()
        let running = try #require(fleet.current)
        #expect(running.id == id && running.running)
        #expect(fleet.problem == nil)
        #expect(fleet.samples.count == 1)
        #expect(fleet.logs.contains("desktop-probe"))
        fleet.open(.logs, for: running, stream: client.stream)
        let console = fleet.console
        try await waitForConsole(console) { console.text.contains("desktop-probe") || !console.active }
        try #require(console.active && !console.text.contains("desktop-live"))
        _ = try await client.run(["exec", id, "/bin/touch", "/tmp/emit"])
        try await waitForConsole(console) { console.text.contains("desktop-live") }
        console.stop()
        #expect(!console.active && console.text.contains("desktop-live"))
        fleet.open(.shell, for: running, stream: client.stream)
        try await waitForConsole(console) { console.interactive || !console.active }
        try #require(console.interactive)
        try console.send(line: "test -t 0 && test -t 1 && echo guest-$((6 * 7))")
        try await waitForConsole(console) { console.text.contains("guest-42") || !console.active }
        try #require(console.active && console.text.contains("guest-42"))
        try console.send(line: "exit 17")
        try await waitForConsole(console) { !console.active }
        #expect(console.status == "Exited 17")
        console.reset()
        let link = try running.orchardLink(in: await runtime.containers())
        #expect(link.absoluteString == "orchard://container/" + running.name)
        _ = try await client.run(["rename", id, "renamed-desktop-probe"])
        await fleet.refresh()
        let renamed = try #require(fleet.current)
        #expect(renamed.name != running.name && renamed.id == running.id)
        #expect(try renamed.orchardLink(in: await runtime.containers()) == link)
        await fleet.change(renamed)
        let stopped = try #require(fleet.current)
        try #require(stopped.state == "exited" && stopped.id == id)
        await fleet.change(stopped)
        #expect(fleet.current?.running == true)
        #expect(fleet.problem == nil)
        _ = try await client.run(["rm", "-f", id])
        await fleet.refresh()
        #expect(fleet.current == nil && fleet.machines.isEmpty)
    } catch {
        await server.stop()
        for entry in store.snapshot().containers.values { try await runtime.delete(entry.runtimeName, force: true) }
        try FileManager.default.removeItem(atPath: directory)
        throw error
    }
    await server.stop()
    try FileManager.default.removeItem(atPath: directory)
}
