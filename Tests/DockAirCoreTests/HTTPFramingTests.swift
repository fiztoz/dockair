import Foundation
import Testing

@testable import DockAirCore

/// A chunked sender may already be committing another write when the server sends 413.
/// Make that race deterministic by delaying the write until the response side reaches EOF.
@Test func oversizedChunkedUploadCanReadTheFinalResponseWhileStillWriting() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: FixtureRuntime())
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let script = #"""
        import json, socket, sys, time
        with socket.socket(socket.AF_UNIX) as s:
            s.settimeout(3)
            s.connect(sys.argv[1])
            s.sendall(b'POST /v1.45/images/create?fromImage=alpine HTTP/1.1\r\n'
                      b'Host: localhost\r\nExpect: 100-continue\r\nTransfer-Encoding: chunked\r\n\r\n')
            wire = s.makefile('rb')
            assert wire.readline().startswith(b'HTTP/1.1 100 ')
            assert wire.readline() == b'\r\n'
            # One unfinished 2 MiB chunk. Do not finish the body or close the sending side.
            s.sendall(b'200000\r\n' + b'x' * ((1 << 20) + 1))
            head, body = wire.read().split(b'\r\n\r\n', 1)
            assert head.startswith(b'HTTP/1.1 413 '), head
            assert json.loads(body)['message'] == 'request body exceeds 1048576 bytes'
            s.sendall(b'x' * 1024)  # A full close here gives curl EPIPE instead of the 413.
            # A sender that ignores the response must not keep the connection indefinitely.
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline:
                time.sleep(0.05)
                try:
                    s.sendall(b'x')
                except (BrokenPipeError, ConnectionResetError):
                    break
            else:
                raise AssertionError('rejected request was never closed')
        """#
    do {
        _ = try await ProcessRunner(binary: "/usr/bin/python3").checked(
            ["-c", script, server.socket], timeout: .seconds(10))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

/// Go's server, and so Moby, chunks an HTTP/1.1 response of unknown length. docker-py reads a
/// stream piece by piece only when it is chunked (`_stream_helper`); otherwise it waits for the
/// end of the body and parses all of it as one JSON value, so `events(decode=True)` never
/// returned and decoded pull, build and stats streams failed.
@Test func streamedResponsesAreChunkedForHTTP11() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let log = directory + "/stdio.log"
    try Data("framed\n".utf8).write(to: URL(fileURLWithPath: log))
    let runtime = FixtureRuntime()
    await runtime.useLog(log)
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let created = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=framing",
            body: JSON.object(["Image": "alpine:3.22"]).data()))
    #expect(created.status == 201)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let script = #"""
        import socket, sys
        def exchange(request):
            s = socket.socket(socket.AF_UNIX)
            s.settimeout(5)
            s.connect(sys.argv[1])
            s.sendall(request)
            data = b''
            while True:
                chunk = s.recv(65536)
                if not chunk: break
                data += chunk
            s.close()
            head, _, body = data.partition(b'\r\n\r\n')
            return head.lower(), body
        def dechunk(body):
            out = b''
            while True:
                size, _, rest = body.partition(b'\r\n')
                count = int(size, 16)
                if count == 0:
                    assert rest == b'\r\n', rest
                    return out
                assert rest[count:count + 2] == b'\r\n', rest
                out += rest[:count]
                body = rest[count + 2:]
        frame = b'\x01\x00\x00\x00\x00\x00\x00\x07framed\n'
        path = b'/v1.45/containers/framing/logs?stdout=1'
        head, body = exchange(b'GET ' + path + b' HTTP/1.1\r\nHost: localhost\r\n\r\n')
        assert head.startswith(b'http/1.1 200'), head
        assert b'transfer-encoding: chunked' in head and b'content-length:' not in head, head
        assert dechunk(body) == frame, body
        # HTTP/1.0 has no chunked coding: the body ends when the connection closes.
        head, body = exchange(b'GET ' + path + b' HTTP/1.0\r\n\r\n')
        assert head.startswith(b'http/1.1 200'), head
        assert b'transfer-encoding:' not in head and b'content-length:' not in head, head
        assert body == frame, body
        # A response of known length keeps its Content-Length.
        head, body = exchange(b'GET /_ping HTTP/1.1\r\nHost: localhost\r\n\r\n')
        assert b'content-length: %d' % len(body) in head and b'transfer-encoding:' not in head, head
        print('framing-ok')
        """#
    do {
        let result = try await ProcessRunner(binary: "/usr/bin/python3").run(
            ["-c", script, server.socket], timeout: .seconds(10))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("framing-ok"))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
