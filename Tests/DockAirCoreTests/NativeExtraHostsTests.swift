import Foundation
import Testing

@testable import DockAirCore

/// `--add-host` entries, `host-gateway` and the self record resolve through
/// the guest's own resolver, and the self record follows a restart.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeExtraHosts() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    var created: [String] = []
    func call(_ arguments: [String]) async throws -> String {
        let result = try await docker.run(arguments, timeout: .seconds(120))
        try #require(result.code == 0, "\(arguments): \(String(decoding: result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func cleanup() async {
        for id in created { _ = try? await docker.run(["rm", "-f", id], timeout: .seconds(60)) }
        await server.stop()
    }
    /// The address the guest resolves for `name`, and the guest's own IPv4 and default gateway.
    func observe(_ id: String, _ name: String) async throws -> (resolved: String, own: String, gateway: String) {
        let script =
            "getent hosts \(name) | awk '{print $1}'; ip -4 -o addr show eth0 | awk '{split($4,a,\"/\"); print a[1]}'; "
            + "ip route | awk '/^default/ {print $3}'"
        let lines = try await call(["exec", "--user", "nobody", id, "sh", "-c", script]).split(separator: "\n")
        try #require(lines.count == 3, "\(lines)")
        return (String(lines[0]), String(lines[1]), String(lines[2]))
    }
    do {
        try await ensureNativeImage(runtime, "alpine:3.22")
        let id = try await call([
            "run", "-d", "--add-host", "db.internal:10.1.2.3", "--add-host", "host.docker.internal:host-gateway",
            "alpine:3.22", "sleep", "300",
        ])
        created.append(id)
        let hostname = try await call(["exec", id, "hostname"])
        let db = try await observe(id, "db.internal")
        #expect(db.resolved == "10.1.2.3")
        let host = try await observe(id, "host.docker.internal")
        #expect(host.resolved == host.gateway, "host-gateway \(host.resolved) vs default route \(host.gateway)")
        let own = try await observe(id, hostname)
        #expect(own.resolved == own.own, "self record \(own.resolved) vs eth0 \(own.own)")
        // The file is the gateway's, read-only in the guest.
        let write = try await docker.run(["exec", id, "sh", "-c", "echo x >> /etc/hosts"], timeout: .seconds(60))
        #expect(write.code != 0)

        _ = try await call(["restart", "-t", "1", id])
        let again = try await observe(id, hostname)
        #expect(again.resolved == again.own, "after restart: self record \(again.resolved) vs eth0 \(again.own)")
        #expect(try await observe(id, "db.internal").resolved == "10.1.2.3")
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}
