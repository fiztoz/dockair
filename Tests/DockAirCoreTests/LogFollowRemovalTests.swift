import Foundation
import Synchronization
import Testing

@testable import DockAirCore

/// docker-py's foreground `containers.run(image, command, remove=True)` follows the log, waits,
/// removes the container, and only then reads what the stream holds. The stream must end with
/// the log alone, not with a diagnostic about the container that is gone.
@Test func followedLogsEndQuietlyWhenTheContainerIsRemoved() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let log = directory + "/stdio.log"
    try Data("hello-run\n".utf8).write(to: URL(fileURLWithPath: log))
    let runtime = FixtureRuntime()
    let process = ControlledProcess()
    await runtime.holdProcess(process)
    await runtime.useLog(log)
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let created = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=foreground",
            body: JSON.object(["Image": "alpine:3.22"]).data()))
    #expect(created.status == 201)
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/foreground/start")).status == 204)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let received = Mutex(Data())
    let client = Task {
        try await ProcessRunner(binary: "/usr/bin/curl").stream(
            [
                "--silent", "--show-error", "--no-buffer", "--unix-socket", server.socket,
                "http://localhost/v1.45/containers/foreground/logs?follow=1&stdout=1&stderr=1",
            ], timeout: .seconds(10)
        ) { stream, data in
            if stream == 1 { received.withLock { $0.append(data) } }
        }
    }
    do {
        let expected = logFrame(1, "hello-run\n")
        try await eventually { received.withLock { $0 == expected } }
        // Still following: the container is running.
        try await Task.sleep(for: .milliseconds(300))
        #expect(received.withLock { $0 } == expected)
        let removed = await gateway.handle(try Request(method: "DELETE", uri: "/containers/foreground?force=1"))
        #expect(removed.status == 204, "\(String(decoding: removed.body, as: UTF8.self))")
        #expect(try await client.value == 0)
        #expect(received.withLock { $0 } == expected, "\(String(decoding: received.withLock { $0 }, as: UTF8.self))")
        await process.finish(0)
        await gateway.closeStreams()
        await server.stop()
    } catch {
        client.cancel()
        _ = try? await client.value
        await process.finish(0)
        await gateway.closeStreams()
        await server.stop()
        throw error
    }
}
