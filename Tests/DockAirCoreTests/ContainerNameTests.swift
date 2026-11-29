import Foundation
import Testing

@testable import DockAirCore

@Test func containerNamesHaveNoLengthLimitButOtherNamesKeepSixtyThree() throws {
    let long = "reaper_" + String(repeating: "a", count: 64)
    try checkName(long, limit: nil)
    #expect(throws: APIError.self) { try checkName(long) }
    #expect(throws: APIError.self) { try checkName("_reaper", limit: nil) }
    #expect(throws: APIError.self) { try checkName("bad/name", limit: nil) }
}

/// testcontainers-go names its reaper `reaper_` plus a 64-character session ID; Moby accepts
/// any length, while Apple's container IDs stop at 63.
@Test(.enabled(if: (try? executablePath("docker")) != nil))
func longContainerNameDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let long = "reaper_" + String(repeating: "0123456789abcdef", count: 4)
    let limit = String(repeating: "x", count: 63)
    do {
        for name in [long, limit] {
            let created = try await docker.run(["create", "--name", name, "alpine:3.22", "true"])
            #expect(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
            let inspect = try await docker.run(["inspect", "-f", "{{.Name}}", name])
            #expect(String(decoding: inspect.stdout, as: UTF8.self) == "/\(name)\n")
        }
        let records = store.snapshot().containers.values
        let longRecord = try #require(records.first { $0.name == long })
        #expect(longRecord.runtimeName == "dockair-" + longRecord.id.prefix(48))
        #expect(records.first { $0.name == limit }?.runtimeName == limit)

        let renamed = long + "_renamed"
        #expect(try await docker.run(["rename", limit, renamed]).code == 0)
        #expect(store.snapshot().containers.values.first { $0.name == renamed }?.runtimeName == limit)

        // Volume names follow Moby's local driver, which has no 63-character limit; networks keep it.
        let volume = try await docker.run(["volume", "create", String(repeating: "v", count: 64)])
        #expect(volume.code == 0, "\(String(decoding: volume.stderr, as: UTF8.self))")
        let tooLong = try await docker.run(["volume", "create", String(repeating: "v", count: 256)])
        #expect(tooLong.code != 0 && String(decoding: tooLong.stderr, as: UTF8.self).contains("1–255"))
        let network = try await docker.run(["network", "create", String(repeating: "n", count: 64)])
        #expect(network.code != 0 && String(decoding: network.stderr, as: UTF8.self).contains("1–63"))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
