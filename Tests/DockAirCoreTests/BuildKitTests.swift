import Foundation
import NIOPosix
import Synchronization
import Testing

@testable import DockAirCore

func buildKitFixture() async -> FixtureRuntime {
    let runtime = FixtureRuntime()
    await runtime.replaceSnapshot("buildkit", with: ["status": ["state": "running"]])
    return runtime
}

@Test func buildKitDisconnectClosesStdinBeforeJoiningTheReader() async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let link = try await BuildKitLink.make(on: group.next(), mode: .server, streams: HTTPConnections())
    let console = try ConsoleSession(openStdin: true)
    let reader = try #require(await console.stdin)
    // Model a failed input stream while the native dial-stdio process waits for EOF.
    link.raw.continuation.finish(throwing: POSIXError(.ECONNRESET))
    let bridge = Task {
        try await link.raw.bridge(console: console, detachKeys: [], closeStdin: true, closeOnDisconnect: true) { _ in
            while try await !readChunk(reader).isEmpty {}
        }
    }
    do {
        try await eventually { await !console.acceptsInput }
    } catch {
        Issue.record("The disconnected bridge kept the stdin writer open while waiting for the reader")
        await console.closeInput()
    }
    await #expect(throws: POSIXError.self) { try await bridge.value }
    await console.finish()
    await link.close()
    try await group.shutdownGracefully()
}

@Test func buildKitRequiresRunningReachableBuilder() async throws {
    let runtime = FixtureRuntime()
    await #expect(throws: APIError.self) { try await checkBuildKit(runtime) }
    await runtime.replaceSnapshot("buildkit", with: ["status": ["state": "stopped"]])
    await #expect(throws: APIError.self) { try await checkBuildKit(runtime) }
    #expect(await runtime.executionCount == 0)
    await runtime.replaceSnapshot("buildkit", with: ["status": ["state": "running"]])
    await runtime.probe(code: 1)
    await #expect(throws: APIError.self) { try await checkBuildKit(runtime) }
    await runtime.probe(code: 0)
    try await checkBuildKit(runtime)
    #expect(await runtime.startCount == 0)
    #expect(await runtime.createCount == 0)
}

@Test func buildKitSocketPreservesBinarySessionsAndHalfClose() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = await buildKitFixture()
    let server = try await BuildKitServer.start(runtime: runtime, socket: directory + "/buildkit.sock")
    do {
        let mode = try FileManager.default.attributesOfItem(atPath: server.socket)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        let script = #"""
            import socket, sys, threading
            from concurrent.futures import ThreadPoolExecutor
            def session(index):
                payload = bytes(range(256)) * (8192 + index)
                with socket.socket(socket.AF_UNIX) as s:
                    s.settimeout(10)
                    s.connect(sys.argv[1])
                    def write():
                        s.sendall(payload)
                        s.shutdown(socket.SHUT_WR)
                    writer = threading.Thread(target=write)
                    writer.start()
                    actual = bytearray()
                    while True:
                        chunk = s.recv(65536)
                        if not chunk: break
                        actual.extend(chunk)
                    writer.join(5)
                    assert not writer.is_alive()
                    assert actual == payload, (len(actual), len(payload))
            with ThreadPoolExecutor(max_workers=4) as pool:
                list(pool.map(session, range(12)))
            print('buildkit-binary-sessions-ok')
            """#
        let result = try await ProcessRunner(binary: "/usr/bin/python3").run(
            ["-c", script, server.socket], timeout: .seconds(30))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("buildkit-binary-sessions-ok"))
        await server.stop()
        #expect(await runtime.buildKitConnections == 12)
        #expect(await runtime.buildKitFinished == 12)
        #expect(try await runtime.container("buildkit")["status"]["state"].string == "running")
        #expect(!FileManager.default.fileExists(atPath: server.socket))
    } catch {
        await server.stop()
        throw error
    }
}

@Test func buildKitConnectionLimitRejectsExcessClients() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = await buildKitFixture()
    let server = try await BuildKitServer.start(runtime: runtime, socket: directory + "/buildkit.sock")
    do {
        let script = #"""
            import socket, sys
            sockets = []
            try:
                for _ in range(32):
                    s = socket.socket(socket.AF_UNIX)
                    s.settimeout(5)
                    s.connect(sys.argv[1])
                    sockets.append(s)
                    s.sendall(b'ping')
                    assert s.recv(4) == b'ping'
                with socket.socket(socket.AF_UNIX) as extra:
                    extra.settimeout(5)
                    extra.connect(sys.argv[1])
                    try: assert extra.recv(1) == b''
                    except ConnectionResetError: pass
            finally:
                for s in sockets: s.close()
            """#
        let result = try await ProcessRunner(binary: "/usr/bin/python3").run(
            ["-c", script, server.socket], timeout: .seconds(10))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        await server.stop()
        #expect(await runtime.buildKitConnections == 32)
        #expect(await runtime.buildKitFinished == 32)
    } catch {
        await server.stop()
        throw error
    }
}

@Test(arguments: [false, true])
func buildKitShutdownDrainsPendingExec(disconnectFirst: Bool) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = await buildKitFixture()
    let server = try await BuildKitServer.start(runtime: runtime, socket: directory + "/buildkit.sock")
    await runtime.pauseExecStartup()
    let stopped = Mutex(false)
    let client = Task {
        try await ProcessRunner(binary: "/usr/bin/python3").run(
            [
                "-c", "import socket,sys; s=socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.recv(1)",
                server.socket,
            ], timeout: .seconds(10))
    }
    do {
        try await eventually { await runtime.execStartupPending }
        if disconnectFirst {
            client.cancel()
            _ = try? await client.value
        }
        let stopping = Task {
            await server.stop()
            stopped.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!stopped.withLock { $0 })
        await runtime.releaseExecStartup()
        await stopping.value
        _ = try? await client.value
        #expect(await runtime.buildKitFinished == 1)
        #expect(!FileManager.default.fileExists(atPath: server.socket))
    } catch {
        await runtime.releaseExecStartup()
        client.cancel()
        _ = try? await client.value
        await server.stop()
        throw error
    }
}
