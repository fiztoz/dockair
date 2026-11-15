import Foundation
import Testing

@testable import DockAirCore

/// `docker load` bodies are spooled to disk, so they may exceed the 512 MiB
/// request buffer, and no spool outlives its request or connection.
@Test func imageLoadUploadsAreSpooledPastTheRequestBuffer() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: FixtureRuntime()), socket: directory + "/docker.sock")
    let script = #"""
        import socket, sys
        size, complete = int(sys.argv[2]), sys.argv[3] == "1"
        s = socket.socket(socket.AF_UNIX)
        s.connect(sys.argv[1])
        s.sendall(f"POST /images/load?bogus=1 HTTP/1.1\r\nHost: d\r\nContent-Type: application/x-tar\r\nContent-Length: {size}\r\n\r\n".encode())
        chunk = bytes(1 << 20)
        sent = 0
        limit = size if complete else size // 2
        while sent < limit:
            n = min(len(chunk), limit - sent)
            s.sendall(chunk[:n])
            sent += n
        if not complete:
            s.close()
            print("aborted")
            sys.exit(0)
        response = b""
        while True:
            data = s.recv(65536)
            if not data: break
            response += data
        print(response.split(b"\r\n")[0].decode(), response.split(b"\r\n\r\n", 1)[-1].decode())
        """#
    do {
        let size = 520 << 20
        let result = try await ProcessRunner(binary: "/usr/bin/python3").run(
            ["-c", script, server.socket, String(size), "1"], timeout: .seconds(120))
        let output = String(decoding: result.stdout, as: UTF8.self)
        // The handler, not the request buffer, answers: an unknown option is 501, not 413.
        #expect(output.contains("501") && output.contains("image load option bogus"), "\(output)")
        let aborted = try await ProcessRunner(binary: "/usr/bin/python3").run(
            ["-c", script, server.socket, String(size), "0"], timeout: .seconds(120))
        #expect(String(decoding: aborted.stdout, as: UTF8.self).contains("aborted"))
        try await eventually {
            try FileManager.default.contentsOfDirectory(atPath: store.directory).allSatisfy { !$0.hasPrefix("upload-") }
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
