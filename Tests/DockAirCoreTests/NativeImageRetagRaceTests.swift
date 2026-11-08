import Foundation
import Testing

@testable import DockAirCore

/// Apple's image store rejects a descriptor that changed after it was listed,
/// so creates racing a tag moved by another client must resolve again.
/// Twelve never-started records are created while a private tag moves eight times.
/// Run it alone: Apple serializes lifecycle operations behind one service lock,
/// so this create burst starves concurrent tests under the full native matrix.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_IMAGE_RETAG"] == "1"))
func nativeCreateDuringImageRetag() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    environment["DOCKER_HOST"] = "unix://" + server.socket
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let suffix = String(newID().prefix(12))
    let tag = "dockair-retag-\(suffix):latest"
    let sources = ["alpine:3.22", "python:3.12-alpine"]
    let names = (0..<12).map { "dockair-retag-\($0)-\(suffix)" }
    func cleanup() async {
        for name in names { _ = try? await docker.run(["rm", "-f", name], timeout: .seconds(30)) }
        _ = try? await docker.run(["rmi", tag])
        await server.stop()
    }
    do {
        for source in sources where (try? await runtime.image(source)) == nil {
            let pulled = try await docker.run(["pull", source], timeout: .seconds(300))
            try #require(pulled.code == 0, "\(String(decoding: pulled.stderr, as: UTF8.self))")
        }
        let first = try await runtime.image(sources[0])["configuration"]["descriptor"]["digest"].string
        let second = try await runtime.image(sources[1])["configuration"]["descriptor"]["digest"].string
        try #require(!first.isEmpty && first != second, "the two sources must have distinct digests")
        let tagged = try await docker.run(["tag", sources[0], tag])
        try #require(tagged.code == 0, "\(String(decoding: tagged.stderr, as: UTF8.self))")
        // Bypass this gateway's mutation gate, like another client or gateway
        // sharing Apple's image store. Eight moves cover a standalone batch;
        // an unbounded mover stalled Apple's services under the full matrix.
        let mover = Task {
            var moves = 0
            while moves < 8, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                moves += 1
                try? await runtime.tag(sources[moves % 2], target: tag)
            }
            return moves
        }
        defer { mover.cancel() }
        let results = try await withThrowingTaskGroup(of: CommandResult.self) { group in
            for name in names {
                group.addTask {
                    try await docker.run(
                        [
                            "create", "--pull=never", "--name", name, "--network", "none", "--memory", "256m",
                            "--cpus", "1", tag, "true",
                        ], timeout: .seconds(120))
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        mover.cancel()
        #expect(await mover.value >= 2, "the tag must move while records are created")
        #expect(results.count == names.count)
        for result in results {
            #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        }
        #expect(Set(store.snapshot().containers.values.map(\.name)) == Set(names))
        for record in store.snapshot().containers.values {
            #expect(try await runtime.container(record.runtimeName)["status"]["state"] == "stopped")
        }
        await cleanup()
        #expect(store.snapshot().containers.isEmpty)
        #expect(try await runtime.containers().allSatisfy { !names.contains($0["id"].string) })
    } catch {
        await cleanup()
        throw error
    }
}
