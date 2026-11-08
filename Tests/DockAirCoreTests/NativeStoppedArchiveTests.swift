import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeStoppedContainerArchives() async throws {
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
    let name = "dockair-stopped-copy-" + newID().prefix(10)
    func call(_ arguments: [String]) async throws -> String {
        let result = try await docker.run(arguments, timeout: .seconds(90))
        guard result.code == 0 else {
            throw APIError(
                500, "docker \(arguments): \(String(decoding: result.stdout + result.stderr, as: UTF8.self))")
        }
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func inspect() async throws -> JSON {
        try JSON.decode(Data(try await call(["inspect", "--format", "{{json .State}}", String(name)]).utf8))
    }
    func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
    }
    do {
        try await ensureNativeImage(runtime, "alpine:3.22")
        _ = try await call([
            "create", "--name", String(name), "--memory", "256m", "--network", "none", "alpine:3.22",
            "sh", "-c", "cat /tmp/proof; printf 'workload-ran\\n'; ln -sf /etc /tmp/link; exit 23",
        ])
        let created = try await inspect()
        let original = try store.container(String(name))
        // Reading an image file before any upload must not start the workload.
        _ = try await call(["cp", "\(name):/etc/alpine-release", directory + "/image-file"])
        #expect(try String(contentsOfFile: directory + "/image-file", encoding: .utf8).hasPrefix("3.22"))
        #expect(try await inspect() == created)
        let rejected = await gateway.handle(
            try Request(
                method: "PUT", uri: "/containers/\(name)/archive?path=/tmp",
                body: tarEntry(name: "../escape", content: "rejected")))
        #expect(rejected.status == 400)
        #expect(try await inspect() == created)
        let input = directory + "/proof"
        try Data("before-start\n".utf8).write(to: URL(fileURLWithPath: input))
        _ = try await call(["cp", input, "\(name):/tmp/proof"])
        #expect(try await inspect() == created)
        #expect(try store.container(String(name)).runID == original.runID)
        _ = try await call(["cp", "\(name):/tmp/proof", directory + "/read-before-start"])
        #expect(
            try Data(contentsOf: URL(fileURLWithPath: directory + "/read-before-start")) == Data("before-start\n".utf8))
        _ = try await call(["start", String(name)])
        #expect(try await call(["wait", String(name)]) == "23")
        let logs = try await call(["logs", String(name)])
        #expect(logs == "before-start\nworkload-ran")
        // Wait for the native VM teardown, not just its init-process exit.
        for _ in 0..<100 where try await runtime.container(String(name))["status"]["state"].string != "stopped" {
            try await Task.sleep(for: .milliseconds(50))
        }
        let exited = try await inspect()
        try Data("after-stop\n".utf8).write(to: URL(fileURLWithPath: input))
        _ = try await call(["cp", input, "\(name):/tmp/proof"])
        #expect(try await inspect() == exited)
        #expect(try await call(["logs", String(name)]) == logs)
        _ = try await call(["cp", "\(name):/tmp/proof", directory + "/read-after-stop"])
        #expect(try Data(contentsOf: URL(fileURLWithPath: directory + "/read-after-stop")) == Data("after-stop\n".utf8))
        let unsupported = await gateway.handle(
            try Request(method: "GET", uri: "/containers/\(name)/archive?path=/tmp/link"))
        #expect(unsupported.status == 501)
        #expect(try await inspect() == exited)
        _ = try await call(["start", String(name)])
        #expect(try await call(["wait", String(name)]) == "23")
        #expect(try await call(["logs", String(name)]) == "after-stop\nworkload-ran")
        _ = try await call(["rm", "-f", String(name)])
        #expect(store.snapshot().containers.isEmpty)
        let native = try await runtime.containers()
        #expect(!native.contains { $0["configuration"]["labels"]["io.dockair.archive.parent"].string == original.id })
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: store.directory).allSatisfy {
                !$0.hasPrefix("archive-")
            })
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}
