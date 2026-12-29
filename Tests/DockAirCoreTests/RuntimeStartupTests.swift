import ContainerAPIClient
import ContainerXPC
import ContainerizationError
import Foundation
import Testing

@testable import DockAirCore

private func healthReply(_ version: String) throws -> SystemHealth {
    let reply = [
        "appRoot": "file:///tmp/app", "installRoot": "file:///tmp/install", "apiServerVersion": version,
        "apiServerCommit": "test", "apiServerBuild": "debug", "apiServerAppName": "test",
    ]
    return try JSONDecoder().decode(SystemHealth.self, from: JSONEncoder().encode(reply))
}

@Test func runtimeStartupRetriesOnlyInterruptedHealthChecks() async throws {
    var attempts = 0
    var delays: [Duration] = []
    let result = try await NativeRuntime.startupHealth(
        waitForRuntime: true,
        ping: {
            attempts += 1
            if attempts <= 6 { throw ContainerizationError(.interrupted, message: "offline") }
            return try healthReply("1.8.0")
        }, pause: { delays.append($0) })
    #expect(result.apiServerVersion == "1.8.0")
    #expect(attempts == 7)
    #expect(delays == [1, 2, 4, 8, 10, 10].map { Duration.seconds($0) })
}

@Test func runtimeStartupFailsFastWithoutOptInOrOnPermanentErrors() async throws {
    for wait in [false, true] {
        let code: ContainerizationError.Code = wait ? .internalError : .interrupted
        do {
            _ = try await NativeRuntime.startupHealth(
                waitForRuntime: wait, ping: { throw ContainerizationError(code, message: "fixture") },
                pause: { _ in throw CancellationError() })
            Issue.record("unexpectedly accepted failed handshake")
        } catch let error as ContainerizationError {
            #expect(error.code == code)
        }
    }
    await #expect(throws: APIError.self) {
        try await NativeRuntime.startupHealth(
            waitForRuntime: true, ping: { try healthReply("1.9.0") }, pause: { _ in throw CancellationError() })
    }
}

@Test func runtimeStartupCancellationStopsBackoff() async throws {
    let (waiting, signal) = AsyncStream.makeStream(of: Void.self)
    let task = Task {
        defer { signal.finish() }
        return try await NativeRuntime.startupHealth(
            waitForRuntime: true, ping: { throw ContainerizationError(.interrupted, message: "offline") },
            pause: { _ in
                signal.finish()
                try await Task.sleep(for: .seconds(30))
            })
    }
    for await _ in waiting {}
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeRuntimeStartupAfterUnavailableXPC() async throws {
    var attempts = 0
    let reply = try await NativeRuntime.startupHealth(
        waitForRuntime: true,
        ping: {
            attempts += 1
            if attempts == 1 {
                let missing = XPCClient(service: "io.dockair.test." + UUID().uuidString)
                _ = try await missing.send(XPCMessage(route: "ping"), responseTimeout: .seconds(5))
                throw APIError(500, "unexpected reply from nonexistent service")
            }
            return try await ClientHealthCheck.ping(timeout: .seconds(5))
        },
        pause: { delay in
            try #require(delay == .seconds(1))
        })
    #expect(attempts == 2)
    #expect(compatibleRuntimeVersion(reply.apiServerVersion))
}

private let startupCLI = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent(".build/debug/dockair").path

@Test func runtimeStartupWaitDoesNotMaskInvalidConfiguration() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let cli = ProcessRunner(
        binary: startupCLI,
        environment: ["HOME": directory, "DOCKAIR_DEFAULT_NETWORK_ANCHOR": "0", "DOCKAIR_INIT_IMAGE": ""])
    let state = directory + "/state"
    let result = try await cli.run(["serve", "--wait-for-runtime", "--data-dir", state])
    #expect(result.code != 0)
    #expect(String(decoding: result.stderr, as: UTF8.self).contains("DOCKAIR_INIT_IMAGE"))
    #expect(!FileManager.default.fileExists(atPath: state))
}

@Test func runtimeStartupOnlyPreflightsMissingOrRefusedSocket() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    // An invalid init image makes preflight observable without contacting Apple or spawning a daemon.
    let script = """
        import socket, subprocess, sys
        cli, home = sys.argv[1:]
        path = home + '/docker.sock'
        def start():
            return subprocess.Popen([cli, 'start', '--data-dir', home, '--socket', path],
                env={'HOME':home, 'DOCKAIR_DEFAULT_NETWORK_ANCHOR':'0', 'DOCKAIR_INIT_IMAGE':''},
                stderr=subprocess.PIPE)
        def check(p, expected):
            error = p.communicate(timeout=10)[1]
            assert p.returncode != 0 and expected in error, error
        check(start(), b'DOCKAIR_INIT_IMAGE')
        with socket.socket(socket.AF_UNIX) as listener:
            listener.bind(path)
            listener.listen()
            listener.settimeout(5)
            p = start()
            with listener.accept()[0] as client:
                client.settimeout(5)
                assert client.recv(4096).startswith(b'GET /dockair/status ')
            check(p, b'could not verify gateway status')
        check(start(), b'DOCKAIR_INIT_IMAGE')
        """
    let result = try await ProcessRunner(binary: "/usr/bin/python3").run(["-I", "-c", script, startupCLI, directory])
    #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
}

@Test func runtimeStartupDistinguishesLiveGatewayFromReadyRuntime() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let socket = directory + "/docker.sock"
    let server = try await GatewayServer.start(gateway: gateway, socket: socket)
    let cli = ProcessRunner(
        binary: startupCLI,
        environment: ["HOME": directory, "DOCKAIR_DEFAULT_NETWORK_ANCHOR": "0", "DOCKAIR_INIT_IMAGE": ""])
    let args = ["start", "--data-dir", directory + "/state", "--socket", socket]
    do {
        let wrongSocket = try await cli.run(["start", "--data-dir", directory + "/state", "--socket", socket + ".bad"])
        #expect(wrongSocket.code != 0)
        #expect(String(decoding: wrongSocket.stderr, as: UTF8.self).contains("data directory is in use"))
        await runtime.setRuntimeAvailable(false)
        #expect(try await requestDaemon(socket: socket, path: "/_ping").status == 200)
        let unavailable = try await cli.run(args)
        #expect(unavailable.code != 0)
        #expect(String(decoding: unavailable.stderr, as: UTF8.self).contains("runtime is unavailable"))
        #expect(!FileManager.default.fileExists(atPath: directory + "/state/daemon.log"))
        await runtime.setRuntimeAvailable(true)
        let ready = try await cli.run(args)
        #expect(ready.code == 0)
        #expect(String(decoding: ready.stdout, as: UTF8.self).contains("already running"))
    } catch {
        await server.stop()
        throw error
    }
    await server.stop()
}
