import Foundation
import Testing

@testable import DockAirCore

@Test(arguments: [false, true])
func closedExecOutputReleasesProducer(terminal: Bool) async throws {
    let output = ExecOutput(discardOnClose: terminal)
    let writer = Task { try await output.write(1, Data([1])) }
    var frames = output.stream.makeAsyncIterator()
    _ = try #require(try await frames.next())
    // Disconnect before acknowledging the pending socket write.
    await output.close()
    if terminal {
        try await writer.value
        try await output.write(1, Data([2]))
    } else {
        await #expect(throws: CancellationError.self) { try await writer.value }
        await #expect(throws: CancellationError.self) { try await output.write(1, Data([2])) }
    }
}

@Test func cancelledExecOutputReleasesPendingWrite() async throws {
    let output = ExecOutput(discardOnClose: false)
    let writer = Task { try await output.write(1, Data([1])) }
    var frames = output.stream.makeAsyncIterator()
    _ = try #require(try await frames.next())
    writer.cancel()
    await #expect(throws: CancellationError.self) { try await writer.value }
    await output.close()
}

@Test(arguments: [false, true], [false, true])
func execOutputSurvivesPausedReader(paused: Bool, startupFailure: Bool) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: FixtureRuntime())
    _ = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=burst",
            body: JSON.object(["Image": "alpine:3.22"]).data()))
    _ = await gateway.handle(try Request(method: "POST", uri: "/containers/burst/start"))
    let execution = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/burst/exec",
            body: JSON.object([
                "Cmd": [.string(startupFailure ? "fixture-start-failure" : "fixture-burst")], "AttachStdout": true,
            ]).data()))
    let id = try JSON.decode(execution.body)["Id"].string
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    do {
        let script = #"""
            import socket, sys, time
            s = socket.socket(socket.AF_UNIX)
            s.settimeout(10)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
            s.connect(sys.argv[1])
            body = b'{"Tty":false}'
            s.sendall(('POST /exec/%s/start HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: tcp\r\nContent-Length: %d\r\n\r\n' % (sys.argv[2], len(body))).encode() + body)
            f = s.makefile('rb')
            assert f.readline().startswith(b'HTTP/1.1 101')
            while f.readline() != b'\r\n': pass
            # The producer must wait while a temporarily slow client stops reading.
            if sys.argv[3] == '1': time.sleep(.25)
            result = bytearray()
            while True:
                head = f.read(8)
                if not head: break
                channel = 2 if sys.argv[4] == '1' else 1
                assert len(head) == 8 and head[:4] == bytes([channel, 0, 0, 0]), head
                data = f.read(int.from_bytes(head[4:], 'big'))
                result.extend(data)
            if sys.argv[4] == '1': assert b'fixture startup failed' in result, result
            else: assert result == b'\xab' * (8 * 1024 * 1024), len(result)
            f.close()
            s.close()
            print('paused-exec-reader-ok')
            """#
        let result = try await ProcessRunner(binary: "/usr/bin/python3").run(
            ["-c", script, server.socket, id, paused ? "1" : "0", startupFailure ? "1" : "0"], timeout: .seconds(15))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("paused-exec-reader-ok"))
        let inspect = await gateway.handle(try Request(method: "GET", uri: "/exec/\(id)/json"))
        let state = try JSON.decode(inspect.body)
        #expect(!state["Running"].bool)
        #expect(state["ExitCode"].int == (startupFailure ? 125 : 0))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
