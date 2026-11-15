import Foundation
import Testing

@testable import DockAirCore

/// `--mount type=tmpfs` reaches the guest with Moby's size and mode options.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeTmpfsMountOptions() async throws {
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
    do {
        try await ensureNativeImage(runtime, "alpine:3.22")
        let result = try await docker.run(
            [
                "run", "--rm", "--network", "none", "--mount",
                "type=tmpfs,target=/scratch,tmpfs-size=8m,tmpfs-mode=1777",
                "alpine:3.22", "sh", "-c",
                "grep ' /scratch ' /proc/mounts; stat -c %a /scratch; df -k /scratch | tail -1 | awk '{print $2}'",
            ], timeout: .seconds(120))
        let output = String(decoding: result.stdout, as: UTF8.self)
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        let lines = output.split(separator: "\n").map(String.init)
        try #require(lines.count == 3, "\(output)")
        #expect(lines[0].hasPrefix("tmpfs /scratch tmpfs "), "\(lines[0])")
        #expect(lines[0].contains("size=8192k"), "\(lines[0])")
        #expect(lines[1] == "1777")
        #expect(lines[2] == "8192")
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
