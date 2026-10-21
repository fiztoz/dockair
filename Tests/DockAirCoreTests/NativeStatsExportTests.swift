import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeDockerStatsAndExport() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let name = "dockair-stats-" + newID().prefix(10)
    func cleanup() async {
        _ = try? await docker.run(["rm", "-f", String(name)], timeout: .seconds(30))
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
    }
    do {
        let run = try await docker.run(
            [
                "run", "-d", "--name", String(name), "--network", "none", "--memory", "256m", "--cpus", "1",
                "alpine:3.22", "sh", "-c", "echo exported > /marker; while :; do :; done",
            ], timeout: .seconds(60))
        #expect(run.code == 0, "\(String(decoding: run.stderr, as: UTF8.self))")
        // The busy loop should show near one vCPU and a nonzero memory sample.
        let stats = try await docker.run(
            ["stats", "--no-stream", "--format", "{{json .}}", String(name)], timeout: .seconds(30))
        #expect(stats.code == 0, "\(String(decoding: stats.stderr, as: UTF8.self))")
        let row = try JSON.decode(stats.stdout)
        let cpu = Double(row["CPUPerc"].string.dropLast()) ?? 0
        #expect(cpu > 50 && cpu < 150, "\(row)")
        #expect(!row["MemUsage"].string.hasPrefix("0B"), "\(row)")
        #expect(row["PIDs"].string != "0", "\(row)")

        let archive = directory + "/rootfs.tar"
        let exported = try await docker.run(["export", "-o", archive, String(name)], timeout: .seconds(120))
        #expect(exported.code == 0, "\(String(decoding: exported.stderr, as: UTF8.self))")
        let listing = try await ProcessRunner(binary: "/usr/bin/tar").run(["-tf", archive], timeout: .seconds(30))
        let entries = String(decoding: listing.stdout, as: UTF8.self).split(separator: "\n").map {
            $0.hasPrefix("./") ? String($0.dropFirst(2)) : String($0)
        }
        #expect(entries.contains("etc/alpine-release"))
        #expect(entries.contains("marker"))
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}
