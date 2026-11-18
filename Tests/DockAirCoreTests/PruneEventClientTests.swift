import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func pruneCompletionEventsDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    // A store-wide collection may reclaim old content even with no matching images.
    await runtime.setGarbageBytes(8192)
    let gateway = Gateway(store: try Store(directory: directory + "/store"), runtime: runtime)
    var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    env["DOCKER_CONFIG"] = directory + "/config"
    try privateDirectory(directory + "/config")
    let docker = try ProcessRunner(binary: executablePath("docker"), environment: env)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    do {
        let host = ["--host", "unix://" + server.socket]
        let kinds = ["container", "network", "image", "volume"]
        for kind in kinds {
            let result = try await docker.run(
                host + [kind, "prune", "--force", "--filter", "label=purpose=prune-event-fixture"],
                timeout: .seconds(10))
            try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        }
        let result = try await docker.run(
            host + [
                "events", "--since", "1", "--until",
                String(format: "%.6f", Date().addingTimeInterval(0.2).timeIntervalSince1970), "--filter", "event=prune",
                "--format", "{{json .}}",
            ], timeout: .seconds(10))
        try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        let rows = try result.stdout.split(separator: 10).map { try JSON.decode(Data($0)) }
        #expect(rows.map { $0["Type"].string } == kinds)
        #expect(rows.allSatisfy { $0["Action"] == "prune" && $0["Actor"]["ID"] == "" })
        #expect(rows.map { $0["Actor"]["Attributes"]["reclaimed"] } == ["0", "0", "8192", "0"])
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
