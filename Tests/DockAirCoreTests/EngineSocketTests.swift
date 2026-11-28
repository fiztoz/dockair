import Foundation
import Testing

@testable import DockAirCore

@Test func dockerSocketBindsReachTheGatewayOnlyWithoutAHostEngine() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let engine = directory + "/engine.sock"
    try Data().write(to: URL(fileURLWithPath: engine))
    let resolvedEngine = URL(fileURLWithPath: engine).resolvingSymlinksInPath().path
    let absent = directory + "/absent/docker.sock"
    func source(_ bind: String, host: String) throws -> String? {
        try store.resolveMounts(
            ["HostConfig": ["Binds": [.string(bind)]]], engineSocket: engine, hostDockerSocket: host
        )
        .0.first?.source
    }
    #expect(try source(absent + ":/var/run/docker.sock", host: absent) == resolvedEngine)
    #expect(try source(directory + "/absent/./docker.sock:/var/run/docker.sock", host: absent) == resolvedEngine)
    #expect(try source(absent + ":/var/run/docker.sock:ro,delegated", host: absent) == resolvedEngine)
    #expect(!FileManager.default.fileExists(atPath: absent))

    // An existing host engine socket is used as it is.
    let present = directory + "/present.sock"
    try Data().write(to: URL(fileURLWithPath: present))
    #expect(
        try source(present + ":/var/run/docker.sock", host: present)
            == URL(fileURLWithPath: present).resolvingSymlinksInPath().path)
    // Other paths are ordinary binds.
    #expect(
        try source(directory + "/other:/x", host: absent)
            == URL(fileURLWithPath: directory + "/other").resolvingSymlinksInPath().path)
}

@Test(
    .enabled(
        if: (try? executablePath("docker")) != nil && !FileManager.default.fileExists(atPath: "/var/run/docker.sock")))
func dockerSocketBindDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        let result = try await docker.run([
            "create", "-v", "/var/run/docker.sock:/var/run/docker.sock", "alpine:3.22", "true",
        ])
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        let id = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let mount = try #require(store.snapshot().containers[id]?.mounts.first)
        #expect(mount.source == URL(fileURLWithPath: server.socket).resolvingSymlinksInPath().path)
        #expect(mount.destination == "/var/run/docker.sock")
        #expect(!FileManager.default.fileExists(atPath: "/var/run/docker.sock"))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
