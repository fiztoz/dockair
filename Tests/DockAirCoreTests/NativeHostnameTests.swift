import Foundation
import Testing

@testable import DockAirCore

/// Apple requires unique attachment hostnames and names the guest after the first label; two
/// containers sharing a Docker hostname both see it.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeSharedHostname() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let prefix = "dockair-hostname-" + newID().prefix(8)
    func command(_ args: [String]) async throws -> String {
        let result = try await docker.run(args, timeout: .seconds(60))
        try #require(result.code == 0, "\(args): \(String(decoding: result.stdout + result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    do {
        // The first stays, so Apple sees both attachments at once.
        _ = try await command(["run", "-d", "--name", "\(prefix)-a", "-h", "web1", "alpine:3.22", "sleep", "60"])
        let first = try await command(["exec", "\(prefix)-a", "hostname"])
        // Apple writes the hosts file, with the hostname, before the process starts.
        let second = try await command([
            "run", "--rm", "--name", "\(prefix)-b", "-h", "web1", "alpine:3.22", "sh", "-c",
            "hostname; getent hosts web1 | awk '{print $2}'",
        ])
        #expect(first == "web1")
        #expect(second == "web1\nweb1", "\(second)")
        // DockAir's extra-hosts file names the self record after the hostname, not the attachment's FQDN.
        // It is rewritten just after the process starts (see the --add-host window), hence the wait.
        let extra = try await command([
            "run", "--rm", "--name", "\(prefix)-c", "-h", "web1", "--add-host", "db:10.0.0.5", "alpine:3.22", "sh",
            "-c", "sleep 1; getent hosts web1 | awk '{print $2}'",
        ])
        #expect(extra == "web1")
        _ = try await command(["rm", "-f", "\(prefix)-a"])
        await server.stop()
    } catch {
        _ = try? await docker.run(["rm", "-f", "\(prefix)-a", "\(prefix)-b", "\(prefix)-c"])
        await server.stop()
        throw error
    }
}
