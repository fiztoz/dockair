import DockAirCore
import Foundation
import Testing

@testable import DockAirDesktop

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_DESKTOP_COMPOSE"] == "1"))
func nativeDesktopCompose() async throws {
    let binary = try #require(ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"])
    let runtime = try await NativeRuntime()
    let image = "docker.io/library/python:3.12-alpine"
    _ = try await runtime.image(image)
    let name = "da-compose-" + String(newID().prefix(12))
    let directory = "/private/tmp/" + name
    let fm = FileManager.default
    try fm.createDirectory(
        atPath: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let config = directory + "/config"
    try fm.createDirectory(atPath: config + "/cli-plugins", withIntermediateDirectories: true)
    try fm.createSymbolicLink(
        atPath: config + "/cli-plugins/docker-compose", withDestinationPath: try executablePath("docker-compose"))
    let file = directory + "/compose.yaml"
    let spec = """
        services:
          web: &probe
            image: \(image)
            pull_policy: never
            network_mode: none
            mem_limit: 256m
            cpus: 1
            command: [/bin/sh, -c, 'echo desktop-compose; exec sleep 180']
          worker: *probe
        """
    try spec.write(toFile: file, atomically: true, encoding: .utf8)
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime, containerBinary: binary)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let client = DesktopClient(environment: [
        "DOCKAIR_HOME": directory, "HOME": directory, "DOCKAIR_DOCKER": try executablePath("docker"),
    ])
    let fleet = Fleet(request: client.run)
    do {
        let runner = ProcessRunner(
            binary: client.executable,
            environment: [
                "HOME": directory, "DOCKER_CONFIG": config, "DOCKER_HOST": "unix://" + client.socket,
                "COMPOSE_DISABLE_ENV_FILE": "1", "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            ])
        _ = try await runner.checked(
            client.arguments([
                "compose", "--project-directory", directory, "-p", name, "-f", file, "up", "--no-build", "--pull",
                "never", "-d",
            ]))
        try fm.removeItem(atPath: file)
        func project() async throws -> DockAirDesktop.ComposeProject {
            let projects = try await fleet.projects()
            try #require(projects.count == 1 && projects.first?.name == name)
            return projects[0]
        }
        var current = try await project()
        try #require(current.services == ["web", "worker"] && current.running == 2 && current.manageable)
        let ids = current.members.map(\.id)
        fleet.selected = ids[0]
        await fleet.refresh()
        #expect(fleet.logs.contains("desktop-compose"))
        fleet.selected = nil
        let restart = try #require(DockAirDesktop.ComposeProject.Plan(current, action: .restart, service: "web"))
        try #require(restart.targets.count == 1)
        try await fleet.apply(restart)
        for action in [Fleet.Action.stop, .start, .stop, .remove] {
            current = try await project()
            try #require(current.members.map(\.id) == ids)
            let plan = try #require(DockAirDesktop.ComposeProject.Plan(current, action: action))
            try #require(plan.targets.count == 2)
            try await fleet.apply(plan)
        }
        let remaining = try await fleet.projects()
        try #require(remaining.isEmpty && store.snapshot().containers.isEmpty)
    } catch {
        for id in store.snapshot().containers.keys {
            _ = try? await client.run(["rm", "-f", id])
        }
        await server.stop()
        if store.snapshot().containers.isEmpty { try fm.removeItem(atPath: directory) }
        throw error
    }
    await server.stop()
    try fm.removeItem(atPath: directory)
}
