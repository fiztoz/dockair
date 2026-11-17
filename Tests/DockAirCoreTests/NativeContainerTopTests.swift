import Foundation
import Testing

@testable import DockAirCore

/// One cached, network-isolated Alpine workload; requires explicit opt-in and changes no context.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_CONTAINER_TOP"] == "1"))
func nativeDockerContainerTop() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    _ = try await runtime.image("alpine:3.22")
    let baseline = Set(try await runtime.containers().map { $0["id"].string })
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    environment["DOCKER_HOST"] = "unix://" + server.socket
    let docker = try ProcessRunner(binary: executablePath("docker"), environment: environment)
    let name = "dockair-top-" + newID().prefix(12)
    func cleanup() async {
        for record in store.snapshot().containers.values {
            _ = try? await docker.run(["rm", "-f", record.id], timeout: .seconds(30))
            if !baseline.contains(record.runtimeName),
                let native = try? await runtime.container(record.runtimeName),
                native["configuration"]["labels"]["io.dockair.id"].string == record.id
            {
                try? await runtime.delete(record.runtimeName, force: true)
            }
        }
        await server.stop()
    }
    do {
        let run = try await docker.run(
            [
                "run", "-d", "--pull=never", "--name", String(name), "--network", "none", "--memory", "256m",
                "--cpus", "1", "alpine:3.22", "sleep", "300",
            ], timeout: .seconds(60))
        try #require(run.code == 0, "\(String(decoding: run.stderr, as: UTF8.self))")
        for options in [[], ["-o", "pid,ppid,user,args"]] {
            let top = try await docker.run(["top", String(name)] + options, timeout: .seconds(20))
            #expect(top.code == 0, "\(String(decoding: top.stderr, as: UTF8.self))")
            let text = String(decoding: top.stdout, as: UTF8.self)
            #expect(text.contains("PID") && text.contains("sleep 300"), "\(text)")
            #expect(!text.contains("ps -") && !text.contains("dockair-top:"), "\(text)")
        }
        let record = try store.container(String(name))
        let response = await gateway.handle(
            try Request(method: "GET", uri: "/containers/\(record.id)/top?ps_args=-o%20pid,ppid,user,args"))
        try #require(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
        let table = try JSON.decode(response.body)
        #expect(table["Titles"] == ["PID", "PPID", "USER", "COMMAND"])
        #expect(table["Processes"] == [["1", "0", "root", "sleep 300"]])
        let noPID = await gateway.handle(
            try Request(method: "GET", uri: "/containers/\(record.id)/top?ps_args=-o%20user,args"))
        #expect(noPID.status == 501)
        let injection = await gateway.handle(
            try Request(
                method: "GET",
                uri: "/containers/\(record.id)/top?ps_args=-o%20pid,args%3Btouch%20/tmp/dockair-top-injected"))
        #expect(injection.status == 500)
        let absent = try await docker.run(["exec", String(name), "test", "!", "-e", "/tmp/dockair-top-injected"])
        #expect(absent.code == 0, "top options were interpreted as a shell command")
        let stopped = try await docker.run(["stop", "--time", "0", String(name)], timeout: .seconds(30))
        #expect(stopped.code == 0)
        #expect(await gateway.handle(try Request(method: "GET", uri: "/containers/\(record.id)/top")).status == 409)
        let removed = try await docker.run(["rm", String(name)], timeout: .seconds(30))
        #expect(removed.code == 0)
        #expect(store.snapshot().containers.isEmpty)
        #expect(Set(try await runtime.containers().map { $0["id"].string }) == baseline)
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}
