import Foundation
import Synchronization
import Testing

@testable import DockAirCore

@Test(arguments: [false, true], [false, true])
func shutdownWaitsForInFlightRequests(disconnectFirst: Bool, streaming: Bool) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.holdImagePull()
    await runtime.pauseImageListing()
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let receivedProgress = Mutex(false)
    let stopped = Mutex(false)
    let client = Task {
        let captured = Mutex(Data())
        return try await ProcessRunner(binary: "/usr/bin/curl").stream(
            [
                "--silent", "--show-error", "--no-buffer", "--unix-socket", server.socket,
                "--request", streaming ? "POST" : "GET",
                streaming
                    ? "http://localhost/v1.45/images/create?fromImage=alpine&tag=3.22"
                    : "http://localhost/v1.45/images/json",
            ], timeout: .seconds(60)
        ) { stream, data in
            guard stream == 1 else { return }
            let ready = captured.withLock { buffer in
                buffer.append(data)
                return String(decoding: buffer, as: UTF8.self).contains("\"progressDetail\"")
            }
            if ready { receivedProgress.withLock { $0 = true } }
        }
    }
    do {
        try await eventually {
            if streaming { return receivedProgress.withLock { $0 } }
            return await runtime.imageListingPending
        }
        if disconnectFirst {
            client.cancel()
            _ = try? await client.value
        }
        let stopping = Task {
            await server.stop()
            stopped.withLock { $0 = true }
        }
        try await eventually { await gateway.closing }
        // The runtime deliberately ignores cancellation until it is released.
        // Shutdown must retain the event loops even after this client's socket closes.
        try await Task.sleep(for: .milliseconds(200))
        #expect(!stopped.withLock { $0 }, "shutdown returned while an HTTP response task was still suspended")
        await runtime.releaseImagePull()
        await runtime.releaseImageListing()
        await stopping.value
        _ = try? await client.value
        #expect(stopped.withLock { $0 })
        #expect(!FileManager.default.fileExists(atPath: server.socket))
    } catch {
        await runtime.releaseImagePull()
        await runtime.releaseImageListing()
        client.cancel()
        _ = try? await client.value
        await server.stop()
        throw error
    }
}

@Test func shutdownClosesIdleStreamingAndUpgradedConnections() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let process = ControlledProcess()
    await runtime.holdProcess(process)
    let log = directory + "/output.log"
    try Data().write(to: URL(fileURLWithPath: log))
    await runtime.useLog(log)
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    for name in ["shutdown-shell", "before-start"] {
        let response = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=" + name,
                body: JSON.object(["Image": "alpine:3.22", "Tty": true, "OpenStdin": true]).data()))
        #expect(response.status == 201)
    }
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/shutdown-shell/start")).status == 204)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    await gateway.onShutdown {
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 { group.addTask { await server.stop() } }
        }
    }
    do {
        let script = #"""
            import json, socket, sys, threading
            sockets = []
            def connect(request=b''):
                s = socket.socket(socket.AF_UNIX)
                s.settimeout(30)
                s.connect(sys.argv[1])
                sockets.append(s)
                if request: s.sendall(request)
                return s
            def request(method, path):
                return (method + ' ' + path + ' HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n').encode()
            def head(s, status):
                data = b''
                while b'\r\n\r\n' not in data:
                    chunk = s.recv(32768)
                    assert chunk, data
                    data += chunk
                assert data.startswith(('HTTP/1.1 ' + str(status)).encode()), data
            connect() # Accepted socket with no request.
            connect(b'POST /containers/create HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1024\r\n\r\n{')
            for path in ['/events', '/containers/shutdown-shell/logs?follow=1&stdout=1']:
                head(connect(request('GET', path)), 200)
            for name in ['shutdown-shell', 'before-start']:
                s = connect(request('POST', '/containers/' + name + '/attach?stream=1&stdin=1&stdout=1'))
                head(s, 200)
                if name == 'shutdown-shell': s.shutdown(socket.SHUT_WR)
            connect(request('POST', '/containers/shutdown-shell/wait'))
            # Race accepted short requests against shutdown as well as existing streams.
            def ping():
                for _ in range(100):
                    try:
                        with socket.socket(socket.AF_UNIX) as s:
                            s.settimeout(30)
                            s.connect(sys.argv[1])
                            s.sendall(request('GET', '/_ping'))
                            while s.recv(32768): pass
                    except OSError: return
            racer = threading.Thread(target=ping)
            racer.start()
            control = connect(request('POST', '/dockair/stop'))
            head(control, 200)
            for s in sockets:
                try:
                    while s.recv(32768): pass
                except ConnectionResetError: pass # Unread partial requests may reset.
                finally: s.close()
            racer.join(30)
            assert not racer.is_alive()
            print('shutdown-all-connections-ok')
            """#
        let result = try await ProcessRunner(binary: "/usr/bin/python3").run(
            ["-c", script, server.socket], timeout: .seconds(60))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("shutdown-all-connections-ok"))
        await server.stop()
        try await eventually { await gateway.subscribers.isEmpty }
        #expect(try await runtime.container("shutdown-shell")["status"]["state"].string == "running")
        #expect(!FileManager.default.fileExists(atPath: server.socket))
    } catch {
        await server.stop()
        throw error
    }
}
