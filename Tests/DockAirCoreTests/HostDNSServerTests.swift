import Foundation
import NIOCore
import NIOPosix
import Synchronization
import Testing

@testable import DockAirCore

private func hostQuery(_ name: String, type: Int = 1, additional: [UInt8] = []) -> [UInt8] {
    var bytes: [UInt8] = [0xab, 0xcd, 1, 0, 0, 1, 0, 0, 0, 0, 0, additional.isEmpty ? 0 : 1]
    for label in name.split(separator: ".") {
        bytes.append(UInt8(label.utf8.count))
        bytes += label.utf8
    }
    return bytes + [0] + HostDNSMessage.word(type) + [0, 1] + additional
}

@Test func hostDNSWireSeparatesAuthorityNamesAndResponseCodes() async throws {
    let names = Mutex<[String]>([])
    let message = HostDNSMessage(zone: "dockair.test") { service, project in
        names.withLock { $0.append(service + "/" + project) }
        switch service {
        case "no-such": return []
        case "failed": throw APIError(503, "private-unrelated-service")
        case "bad-address": return ["127.0.0.1\0bad"]
        default: return ["192.0.2.41", "192.0.2.41", "192.0.2.42"]
        }
    }
    let name = "Worker.HTTP_api.Dev_Project.DockAir.TeSt"
    let query = hostQuery(name)
    let answer = try #require(await message.response(query, udp: true))
    #expect(answer[0...1] == query[0...1])
    #expect(answer[2] == 0x85 && answer[3] == 0 && answer[7] == 2)
    #expect(answer[12..<query.count] == query[12...])  // preserve case in the echoed uncompressed question
    #expect(Array(answer.suffix(4)) == [192, 0, 2, 42])
    #expect(Array(answer[query.count..<(query.count + 12)]) == [0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 0, 0, 4])
    for (candidate, type, code) in [
        ("runner.dockair.test", 28, 0), ("runner.dockair.test", 16, 0),
        ("no-such.project.dockair.test", 28, 3), ("outside.example", 1, 5), ("dockair.test.example", 1, 5),
        ("failed.dev.dockair.test", 1, 2), ("bad-address.dev.dockair.test", 1, 2), ("dockair.test", 1, 0),
    ] {
        let question = hostQuery(candidate, type: type)
        let reply = try #require(await message.response(question, udp: true))
        #expect(Int(reply[3]) == code)
        #expect(reply.count == question.count && reply[7] == 0)
    }
    #expect(
        names.withLock { $0 } == [
            "worker.http_api/dev_project", "runner/", "runner/", "no-such/project", "failed/dev", "bad-address/dev",
        ])
}

@Test func hostDNSWireBoundsNamesCompressionExtraRecordsAndTruncation() async throws {
    let calls = Mutex(0)
    let wire = HostDNSMessage(zone: "dockair.test") { _, _ in
        calls.withLock { $0 += 1 }
        return (1...100).map { "192.0.2." + String($0) }
    }
    let bare = hostQuery("web.project.dockair.test")
    let datagram = try #require(await wire.response(bare, udp: true))
    #expect(datagram.count <= 512 && datagram[2] & 2 != 0)
    let stream = try #require(await wire.response(bare, udp: false))
    #expect(stream[2] & 2 == 0 && stream[7] == 100)
    // An OPT record may reference a prior, known root label. It never changes the lookup name.
    let opt: [UInt8] = [0xc0, UInt8(bare.count - 5), 0, 41, 4, 208, 0, 0, 0, 0, 0, 4, 0, 12, 0, 0]
    let edns = try #require(await wire.response(hostQuery("web.project.dockair.test", additional: opt), udp: true))
    #expect(edns.count > 512 && edns.count <= 1232 && edns[2] & 2 != 0 && edns[11] == 1)
    var unsupportedVersion = opt
    unsupportedVersion[7] = 1
    let version = try #require(
        await wire.response(hostQuery("web.project.dockair.test", additional: unsupportedVersion), udp: true))
    #expect(version[3] == 0 && Array(version.suffix(11))[5] == 1)
    let n = calls.withLock { $0 }
    let header = Array(bare.prefix(12))
    let cycle: [UInt8] = [1, 97, 0xc0, 12, 0, 1, 0, 1]
    var intoLabel = opt
    intoLabel[1] = 13
    var truncatedOPT = opt
    truncatedOPT[11] = 9
    var withTwoQuestions = bare
    withTwoQuestions[5] = 2
    let longLabel = Array("a".utf8) + Array(repeating: UInt8(97), count: 63)
    let tooLongName =
        header + Array(repeating: [UInt8(63)] + longLabel.prefix(63), count: 4).flatMap { $0 } + [0, 0, 1, 0, 1]
    for bytes in [
        header + cycle, header + [0xc0, 0, 0, 1, 0, 1], header + [0xc0, 45, 0, 1, 0, 1],
        header + [64] + longLabel + [0, 0, 1, 0, 1], tooLongName, bare + [0], withTwoQuestions,
        hostQuery("web.project.dockair.test", additional: intoLabel),
        hostQuery("web.project.dockair.test", additional: truncatedOPT),
    ] {
        let reply = try #require(await wire.response(bytes, udp: true))
        #expect(reply.count == 12 && reply[3] == 1 && reply[5] == 0)
    }
    let oversized = await wire.response(Array(repeating: 0, count: 4097), udp: true)
    let incomingAnswer = await wire.response(stream, udp: false)
    #expect(oversized == nil && incomingAnswer == nil)
    #expect(calls.withLock { $0 } == n)
}

@Test func hostDNSListensOnBothLoopbackTransportsAndCancellationReleasesItsPort() async throws {
    let server = try await HostDNSServer.start(zone: "dockair.test", port: 0) { service, project in
        service == "web" && project == "demo" ? ["192.0.2.7"] : []
    }
    do {
        let dig = ProcessRunner(binary: "/usr/bin/dig")
        for transport in ["+notcp", "+tcp"] {
            let bytes = try await dig.checked([
                "@127.0.0.1", "-p", String(server.port), "web.demo.dockair.test.", "A",
                transport, "+short", "+time=2", "+tries=1",
            ])
            #expect(
                String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "192.0.2.7")
        }
        let pipelined = #"""
            import socket, struct, sys
            def frame(tx):
                query = struct.pack("!6H", tx, 0x100, 1, 0, 0, 0) + b"\x03web\x04demo\x07dockair\x04test\x00\x00\x01\x00\x01"
                return struct.pack("!H", len(query)) + query
            with socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=2) as sock:
                def read(size):
                    result = b""
                    while len(result) < size:
                        chunk = sock.recv(size - len(result))
                        assert chunk, "unexpected end of DNS frame"
                        result += chunk
                    return result
                first = frame(1)
                sock.sendall(first[:1])
                sock.sendall(first[1:] + frame(2))
                ids = set()
                for _ in range(2):
                    size, = struct.unpack("!H", read(2))
                    reply = read(size)
                    ids.add(struct.unpack("!H", reply[:2])[0])
                    assert reply[-4:] == bytes([192, 0, 2, 7])
                assert ids == {1, 2}
                sock.sendall(b"\xff\xff")
                assert sock.recv(1) == b"", "oversized frame should close this connection"
            """#
        _ = try await ProcessRunner(binary: "/usr/bin/python3").checked(["-c", pipelined, String(server.port)])
        let waiter = Task { try await server.wait() }
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        let replacement = try await HostDNSServer.start(zone: "dockair.test", port: server.port) { _, _ in [] }
        await replacement.stop()
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test func hostDNSUnwindsTCPWhenUDPPortIsOccupied() async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    // A UDP ephemeral port does not reserve the same TCP port. Establish the
    // listener first so a TCP collision cannot masquerade as the expected UDP error.
    let bound = Mutex<(tcp: any Channel, udp: any Channel, port: Int)?>(nil)
    do {
        do {
            let server = try await HostDNSServer.start(
                zone: "dockair.test", port: 0, lookup: { _, _ in [] },
                beforeUDPBind: { listener, port in
                    let udp = try await DatagramBootstrap(group: group).bind(host: "127.0.0.1", port: port).get()
                    #expect(listener.isActive)
                    bound.withLock { $0 = (listener, udp, port) }
                })
            await server.stop()
            Issue.record("DNS startup succeeded despite a UDP reservation")
        } catch let error as NIOCore.IOError {
            #expect(error.errnoCode == EADDRINUSE)
        }
        let channels = try #require(bound.withLock { $0 })
        #expect(!channels.tcp.isActive)
        #expect(channels.udp.isActive)
        let port = channels.port
        let tcp = try await ServerBootstrap(group: group).childChannelInitializer {
            $0.eventLoop.makeSucceededVoidFuture()
        }
        .bind(host: "127.0.0.1", port: port).get()
        try await tcp.close()
        try await channels.udp.close()
        try await group.shutdownGracefully()
    } catch {
        let reservation = bound.withLock { $0?.udp }
        try? await reservation?.close()
        try? await group.shutdownGracefully()
        throw error
    }
}
