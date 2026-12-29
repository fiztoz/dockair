import ContainerAPIClient
import ContainerXPC
import ContainerizationError
import Foundation
import Testing

@testable import DockAirCore

// Apple 1.8.0 doesn't expose the transport on either API client. Invalidate only
// this test's connections, not the shared service or the user's running VMs.
private func invalidateConnection(of client: some Sendable) throws {
    let connections = Mirror(reflecting: client).children.compactMap { $0.value as? XPCClient }
    try #require(connections.count == 1)
    connections[0].close()
}

extension Gateway {
    // Keep real inventory and native start/stop. Replace only the wait so the
    // failure and subsequent stopped snapshot can be delivered in that order.
    fileprivate func interruptTestWait(_ record: ContainerRecord) async throws {
        reconciliationTask?.cancel()
        await reconciliationTask?.value
        let run = try #require(record.runID)
        let console = try #require(consoles[record.id])
        let process = ControlledProcess()
        observe(record, process: process, console: console, runID: run, started: record.observedStart)
        await process.fail()
        await monitors[record.id]?.value
        try #require(observedExits.failure(run) != nil)
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeInterruptedDatedStop() async throws {
    let directory = try temporaryDirectory()
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let socket = directory + "/docker.sock"
    let name = "dockair-wake-" + newID().prefix(10)
    let docker = ProcessRunner(
        binary: try executablePath("docker"),
        environment: ["DOCKER_HOST": "unix://" + socket, "DOCKER_CONFIG": directory + "/client", "HOME": directory])
    let server = try await GatewayServer.start(gateway: gateway, socket: socket)
    func call(_ args: [String]) async throws -> String {
        let result = try await docker.run(args)
        guard result.code == 0 else { throw APIError(500, String(decoding: result.stderr, as: UTF8.self)) }
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    do {
        let id = try await call([
            "run", "--pull=never", "-d", "--name", String(name), "--network", "none", "--memory", "256m",
            "--cpus", "1", "--restart", "unless-stopped", "docker.io/library/python:3.12-alpine", "sleep", "120",
        ])
        let record = try store.container(id)
        try await gateway.interruptTestWait(record)
        let live = try await runtime.container(record.runtimeName)
        try #require(live["configuration"]["labels"]["io.dockair.id"].string == id)
        try #require(live["status"]["state"].string == "running")
        try await runtime.stop(record.runtimeName, seconds: 1, signal: nil)
        try await eventually {
            try await runtime.container(record.runtimeName)["status"]["state"].string == "stopped"
        }
        let stopped = try await runtime.container(record.runtimeName)
        let started = try #require(record.observedStart)
        try #require(stopped["status"]["startedDate"].string == started)
        await gateway.reconcile()
        try #require(try store.container(id).restartPending)
        let inspect = ["inspect", "-f", "{{.RestartCount}} {{.State.Status}} {{.State.ExitCode}}", id]
        #expect(try await call(inspect) == "0 restarting -1")
        try await eventually {
            await gateway.reconcile()
            return try store.container(id).restartCount == 1
        }
        await gateway.reconcile()
        #expect(try store.container(id).runID != record.runID)
        #expect(try await call(["inspect", "-f", "{{.RestartCount}} {{.State.Status}}", id]) == "1 running")
        _ = try await call(["rm", "-f", id])
        #expect(store.snapshot().containers.isEmpty)
    } catch {
        if let record = try? store.container(String(name)) { _ = try? await call(["rm", "-f", record.id]) }
        await server.stop()
        if store.snapshot().containers.isEmpty { try? FileManager.default.removeItem(atPath: directory) }
        throw error
    }
    await server.stop()
    try FileManager.default.removeItem(atPath: directory)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeGatewayRecoversAfterInvalidXPCConnections() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let socket = directory + "/docker.sock"
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let server = try await GatewayServer.start(gateway: gateway, socket: socket)
    do {
        let containers = runtime.client
        let networks = runtime.networkClient
        _ = try await containers.list()
        _ = try await networks.list()
        try invalidateConnection(of: containers)
        try invalidateConnection(of: networks)
        await #expect(throws: ContainerizationError.self) { try await containers.list() }
        await #expect(throws: ContainerizationError.self) { try await networks.list() }
        _ = try await runtime.health()

        for args in [["ps", "-q"], ["network", "ls", "-q"]] {
            let result = try await docker.run(args, timeout: .seconds(20))
            #expect(result.code == 0, "docker \(args): \(String(decoding: result.stderr, as: UTF8.self))")
        }
    } catch {
        await server.stop()
        throw error
    }
    await server.stop()
}
