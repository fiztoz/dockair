import Foundation
import Testing

@testable import DockAirCore

@Test func logSinceOnlyAcceptsBoundsAtOrBeforeCreation() throws {
    let created = "2024-01-01T00:00:00.123456789Z"
    for value in ["", "0", "false", "1", "1704067200", "1704067200.123456788", "1704067200.123456789"] {
        try validateLogSince(value, created: created)
    }
    for value in [
        "1704067200.123456790", "1704067201", "2024-01-01T00:00:00Z", "1s", "1.-1", "1.1234567890",
        "NaN", "-1", "99999999999999999999999999999999999999999999999999999999999999999999999",
    ] {
        #expect(throws: (any Error).self) { try validateLogSince(value, created: created) }
    }
    #expect(throws: (any Error).self) { try validateLogSince("1", created: "unknown") }
}

@Test func preCreationLogSinceReturnsTheUnmodifiedCombinedLog() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let log = directory + "/stdio.log"
    try Data("out\nerr\n".utf8).write(to: URL(fileURLWithPath: log))
    let runtime = FixtureRuntime()
    await runtime.useLog(log)
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let created = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=log-since",
            body: JSON.object(["Image": "alpine:3.22"]).data()))
    #expect(created.status == 201)
    let record = try #require(store.snapshot().containers.values.first)
    let time = try #require(pruneCreationTime(record.created))
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    do {
        let result = try await ProcessRunner(binary: "/usr/bin/curl").run(
            [
                "--silent", "--show-error", "--unix-socket", server.socket,
                "http://localhost/v1.45/containers/log-since/logs?stdout=1&since=\(time.seconds)&timestamps=false",
            ], timeout: .seconds(10))
        #expect(result.code == 0)
        #expect(result.stdout == logFrame(1, "out\nerr\n"))
        for query in ["since=\(time.seconds + 1)", "since=1&timestamps=1", "since=1&until=1"] {
            let rejected = await gateway.handle(try Request(method: "GET", uri: "/containers/log-since/logs?" + query))
            #expect(rejected.status == 501)
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
