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
