import Foundation
import Testing

@testable import DockAirCore

@Test func interruptedContainerExportReleasesWorkspaceWithoutEvent() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let runtime = FixtureRuntime()
    // Far larger than the socket's receive buffer, so reading a few bytes cannot
    // accidentally complete the response before the client disconnects.
    await runtime.setExportContent(Data(repeating: 0x61, count: 32 * 1024 * 1024))
    let gateway = Gateway(store: store, runtime: runtime)
    await gateway.reconcile()
    let created = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=interrupted",
            body: JSON.object(["Image": "alpine:3.22"]).data()))
    try #require(created.status == 201)
    let record = try store.container("interrupted")
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    do {
        let script = #"""
            import socket, sys
            with socket.socket(socket.AF_UNIX) as s:
                s.settimeout(5)
                s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
                s.connect(sys.argv[1])
                s.sendall(b'GET /v1.45/containers/interrupted/export HTTP/1.1\r\nHost: localhost\r\n\r\n')
                data = b''
                while b'\r\n\r\n' not in data:
                    chunk = s.recv(1)
                    assert chunk, 'EOF before headers'
                    data += chunk
                assert data.startswith(b'HTTP/1.1 200 '), data
                assert b'transfer-encoding: chunked' in data.lower(), data
                size = b''
                while not size.endswith(b'\r\n'):
                    digit = s.recv(1)
                    assert digit and len(size) < 32, 'bad first chunk header'
                    size += digit
                assert int(size.strip(), 16) > 0 and s.recv(1) == b'a', 'no archive payload'
                print('disconnected-after-response-start')
            """#
        let result = try await ProcessRunner(binary: "/usr/bin/python3").run(
            ["-I", "-B", "-c", script, server.socket], timeout: .seconds(10))
        try #require(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("disconnected-after-response-start"))
        #expect(await runtime.exports == [record.runtimeName])
        // This must happen while the gateway remains running, not as a side effect of shutdown.
        try await eventually {
            try FileManager.default.contentsOfDirectory(atPath: directory + "/state").allSatisfy {
                !$0.hasPrefix("archive-")
            }
        }
        #expect(await gateway.eventHistory.events.filter { $0["Action"] == "export" }.isEmpty)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
