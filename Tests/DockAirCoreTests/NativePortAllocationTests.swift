import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeDockerAutomaticPorts() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    var server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let name = "dockair-autoports-" + newID().prefix(10)
    func call(_ arguments: [String]) async throws -> String {
        let result = try await docker.run(arguments, timeout: .seconds(90))
        guard result.code == 0 else {
            throw APIError(
                500, "docker \(arguments): \(String(decoding: result.stdout + result.stderr, as: UTF8.self))")
        }
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func checkHTTP(_ port: String) async throws {
        let url = "http://127.0.0.1:\(port)/"
        let curl = ProcessRunner(binary: try executablePath("curl"))
        var content = ""
        for _ in 0..<40 {
            let result = try await curl.run(
                ["--noproxy", "*", "--silent", "--show-error", "--fail", "--max-time", "1", url], timeout: .seconds(5))
            content = String(decoding: result.stdout, as: UTF8.self)
            if result.code == 0 && content == "dynamic-cli-ok" { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        if content != "dynamic-cli-ok" {
            let state = try await call(["inspect", "--format", "{{json .State}}", String(name)])
            let logs = try await call(["logs", String(name)])
            throw APIError(500, "HTTP not ready; state=\(state); logs=\(logs)")
        }
    }
    do {
        try await ensureNativeImage(runtime, "python:3.12-alpine")
        for options in [["-P", "--expose", "8080", "--expose", "8081/udp"], ["-p", "127.0.0.1::8080"]] {
            _ = try await call(
                ["create", "--name", String(name), "--memory", "256m"] + options + [
                    "python:3.12-alpine", "sh", "-c",
                    "mkdir -p /tmp/www; printf dynamic-cli-ok > /tmp/www/index.html; exec python3 -m http.server 8080 --directory /tmp/www",
                ])
            let record = try store.container(String(name))
            let bindings = record.config["HostConfig"]["PortBindings"]
            let binding = try #require(bindings["8080/tcp"].array.first)
            let port = binding["HostPort"].string
            #expect(Int(port).map { (32768...49151).contains($0) } == true)
            _ = try await call(["start", String(name)])
            try await checkHTTP(port)
            let native = try await runtime.container(record.runtimeName)
            #expect(reservedHostPorts(snapshot: Snapshot(), native: [native]).contains("\(port)/tcp"))
            #expect(try await call(["port", String(name), "8080/tcp"]) == "\(binding["HostIp"].string):\(port)")

            // Native forwarding and persisted port reporting survive gateway recovery.
            await server.stop()
            try await checkHTTP(port)
            server = try await GatewayServer.start(
                gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
            let inspected = try await call(["inspect", "--format", "{{json .NetworkSettings.Ports}}", String(name)])
            #expect(try JSON.decode(Data(inspected.utf8)) == bindings)
            _ = try await call(["stop", "-t", "1", String(name)])
            _ = try await call(["start", String(name)])
            try await checkHTTP(port)
            #expect(try store.container(String(name)).config["HostConfig"]["PortBindings"] == bindings)
            _ = try await call(["rm", "-f", String(name)])
        }
        #expect(store.snapshot().containers.isEmpty)
        await server.stop()
    } catch {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
        throw error
    }
}
