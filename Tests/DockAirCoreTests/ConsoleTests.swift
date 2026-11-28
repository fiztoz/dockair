import ContainerXPC
import Darwin
import Foundation
import Testing

@testable import DockAirCore

@Test func xpcTransferPreservesCallerDescriptor() throws {
    let descriptor = open("/dev/null", O_RDONLY)
    #expect(descriptor >= 0)
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
    let message = XPCMessage(route: "dockair.test.descriptor")
    let transferred = try #require(xpcTransferStdio([handle, nil, nil])[0])
    message.set(key: "stdin", value: transferred)
    let stillOpen = fcntl(descriptor, F_GETFD) >= 0
    if stillOpen { close(descriptor) }
    #expect(stillOpen, "XPC transfer must not consume a descriptor still owned by a local FileHandle")
}

@Test func childProcessesDoNotRetainStoreLocks() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    var store: Store? = try Store(directory: directory)
    #expect(store != nil)
    var arguments = [strdup("/bin/sleep"), strdup("5"), nil]
    defer { for argument in arguments { free(argument) } }
    var child: pid_t = 0
    let result = posix_spawn(&child, "/bin/sleep", nil, nil, &arguments, nil)
    guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
    defer {
        kill(child, SIGKILL)
        waitpid(child, nil, 0)
    }
    store = nil
    let reopened = try Store(directory: directory)
    #expect(reopened.snapshot().containers.isEmpty)
}

@Test func detachSequencesSurviveChunkBoundaries() throws {
    var escape = DetachSequence(keys: try parseDetachKeys(""))
    #expect(escape.consume(Data([97, 16])).0 == Data([97]))
    #expect(escape.consume(Data([16, 98, 16])).0 == Data([16, 16, 98]))
    let (data, detached) = escape.consume(Data([17, 99]))
    #expect(data.isEmpty && detached)
    #expect(try parseDetachKeys("ctrl-x,ctrl-y") == [24, 25])
    #expect(try parseDetachKeys("ctrl-@,ctrl-[,ctrl-_,x") == [0, 27, 31, 120])
    #expect(throws: (any Error).self) { try parseDetachKeys("ctrl-invalid") }
}

@Test func closedGuestStdinFailsWithoutSignallingTheGateway() async throws {
    let console = try ConsoleSession(openStdin: true)
    let reader = try #require(await console.stdin)
    try reader.close()
    await #expect(throws: (any Error).self) { try await console.write(Data("closed".utf8)) }
    await console.finish()
}

@Test func foregroundCLIWaitsForStartAndDrainsShortRuns() async throws {
    guard let docker = try? executablePath("docker") else { return }
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let payload = Data(String(repeating: "foreground-output\n", count: 10000).utf8)
    let path = directory + "/output.log"
    try payload.write(to: URL(fileURLWithPath: path))
    let runtime = FixtureRuntime()
    await runtime.useLog(path)
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    do {
        for flags in [[], ["-t"]] {
            // Only bounds a hang: the parallel suite has held docker CLI runs for several seconds.
            let result = try await ProcessRunner(binary: docker, environment: environment).run(
                ["run"] + flags + ["--network", "none", "alpine:3.22", "printf", "fixture"], timeout: .seconds(30))
            #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
            #expect(result.stdout == payload)
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test func terminalDimensionsAndExecModesValidate() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory)
    let gateway = Gateway(store: store, runtime: runtime)
    let response = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=tty-validation",
            body: JSON.object(["Image": "alpine:3.22", "Tty": true, "OpenStdin": true]).data()))
    #expect(response.status == 201)
    for uri in ["?h=0&w=80", "?h=24&w=65536", "?h=-1&w=80", "?h=x&w=80"] {
        let response = await gateway.handle(try Request(method: "POST", uri: "/containers/tty-validation/resize" + uri))
        #expect(response.status == 400)
    }
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/tty-validation/start")).status == 204)
    let execution = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/tty-validation/exec",
            body: JSON.object(["Cmd": ["sh"], "Tty": true, "AttachStdin": true, "ConsoleSize": [24, 80]]).data()))
    let id = try JSON.decode(execution.body)["Id"].string
    #expect(execution.status == 201)
    let malformed = await gateway.handle(
        try Request(
            method: "POST", uri: "/exec/\(id)/start", body: JSON.object(["Tty": true, "ConsoleSize": [24]]).data()))
    #expect(malformed.status == 400)
    let multiplexed = await gateway.handle(
        try Request(method: "POST", uri: "/exec/\(id)/start", body: JSON.object(["Tty": false]).data()))
    #expect(multiplexed.status == 101)
    await gateway.closeStreams()
}

@Test(arguments: [true, false])
func upgradedSocketPreservesEarlyBinaryStdinAndHalfClose(negotiated: Bool) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    _ = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=echo-input",
            body: JSON.object(["Image": "alpine:3.22"]).data()))
    _ = await gateway.handle(try Request(method: "POST", uri: "/containers/echo-input/start"))
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    do {
        let script = #"""
            import http.client, json, socket, sys
            negotiated = sys.argv[2] == '1'
            class UnixHTTP(http.client.HTTPConnection):
                def connect(self):
                    self.sock = socket.socket(socket.AF_UNIX)
                    self.sock.connect(sys.argv[1])
            def api(method, path, body=None):
                c = UnixHTTP('localhost', timeout=5)
                c.request(method, path, json.dumps(body) if body else None)
                r = c.getresponse()
                result = json.loads(r.read())
                assert r.status < 300, result
                c.close()
                return result
            payload = bytes(range(256)) * 4096
            for tty, raw in ((False, False), (True, True), (False, True), (True, False)):
                created = api('POST', '/containers/echo-input/exec', {'Cmd':['fixture-echo'], 'AttachStdin':True, 'AttachStdout':True, 'Tty':tty})
                body = json.dumps({'Tty':raw}).encode()
                s = socket.socket(socket.AF_UNIX)
                # sendall's timeout bounds the whole ~1 MiB send, not each chunk:
                # a throughput floor. Under full-suite load the echo runs near
                # 250 KiB/s; a stalled stream or lost half-close still times out.
                s.settimeout(30)
                s.connect(sys.argv[1])
                upgrade = 'Connection: Upgrade\r\nUpgrade: tcp\r\n' if negotiated else ''
                request = ('POST /exec/%s/start HTTP/1.1\r\nHost: localhost\r\n%sContent-Length: %d\r\n\r\n' % (created['Id'],upgrade,len(body))).encode()
                # Terminal data excludes the configured escape sequence.
                expected = payload if not tty else b'terminal-input\x00\x03\xff' * 4096
                # Without Upgrade, wait for the HTTP response before sending
                # raw stdin, matching Dockerode's HttpDuplex client.
                early = 256 if negotiated else 0
                s.sendall(request + body + expected[:early])
                f = s.makefile('rb')
                status = f.readline()
                assert status.startswith(b'HTTP/1.1 101' if negotiated else b'HTTP/1.1 200'), status
                headers = bytearray()
                while True:
                    line = f.readline()
                    if line == b'\r\n': break
                    assert line
                    headers.extend(line.lower())
                assert b'transfer-encoding:' not in headers and b'content-length:' not in headers, headers
                assert (b'upgrade: tcp' in headers) == negotiated, headers
                import threading
                def send():
                    s.sendall(expected[early:])
                    s.shutdown(socket.SHUT_WR)
                writer = threading.Thread(target=send)
                writer.start()
                actual = bytearray()
                if raw:
                    actual.extend(f.read())
                else:
                    while True:
                        head = f.read(8)
                        if not head: break
                        assert len(head) == 8 and head[:4] == b'\x01\x00\x00\x00', head
                        actual.extend(f.read(int.from_bytes(head[4:], 'big')))
                writer.join(5)
                assert bytes(actual) == expected, (len(actual),len(expected))
                inspected = api('GET', '/exec/%s/json' % created['Id'])
                assert inspected['ExitCode'] == 7 and inspected['ProcessConfig']['tty'] == tty
                f.close()
                s.close()
            print('binary-stdin-half-close-ok')
            """#
        // Outlasts the script's own 30 s socket timeouts so a stall reports its traceback.
        let result = try await ProcessRunner(binary: "/usr/bin/python3").run(
            ["-c", script, server.socket, negotiated ? "1" : "0"], timeout: .seconds(90))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("binary-stdin-half-close-ok"))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
