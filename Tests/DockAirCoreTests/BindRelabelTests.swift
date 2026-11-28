import Foundation
import Testing

@testable import DockAirCore

/// Supabase mounts its database scripts with `:Z`. Moby skips SELinux relabelling when SELinux
/// is off, as it is in Apple's guests, and accepts one of ro/rw with one of z/Z.
@Test func bindOptionsAcceptSELinuxRelabelModes() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let source = directory + "/source"
    try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: false)
    for (option, readOnly) in [
        ("rw,Z", false), ("z", false), ("ro,z", true), ("Z,ro", true), ("cached", false), ("", false),
    ] {
        let (mounts, _) = try store.resolveMounts(["HostConfig": ["Binds": .strings(["\(source):/data:\(option)"])]])
        #expect(mounts.first?.rw == !readOnly, "\(option)")
    }
    for option in ["rw,ro", "z,Z", "rw,shared", "rw,", "z,,cached"] {
        #expect(throws: APIError.self, "\(option)") {
            try store.resolveMounts(["HostConfig": ["Binds": .strings(["\(source):/data:\(option)"])]])
        }
    }
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func bindRelabelDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: FixtureRuntime()), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        let created = try await docker.run(["create", "-v", directory + ":/scripts:rw,Z", "alpine:3.22", "true"])
        #expect(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
        #expect(store.snapshot().containers.values.first?.mounts.first?.rw == true)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
