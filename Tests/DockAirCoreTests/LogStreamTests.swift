import Foundation
import Testing

@testable import DockAirCore

func logFrame(_ stream: UInt8, _ text: String) -> Data {
    var data = Data([stream, 0, 0, 0])
    var size = UInt32(text.utf8.count).bigEndian
    withUnsafeBytes(of: &size) { data.append(contentsOf: $0) }
    data.append(contentsOf: text.utf8)
    return data
}

/// Apple keeps one log for both streams, and DockAir reports all of it as stdout.
/// Testcontainers for Python reads each stream with its own request on every log wait, so a
/// stderr-only request has to answer, with nothing.
@Test func stderrOnlyLogsAreEmptyBecauseTheWholeLogIsStdout() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let log = directory + "/stdio.log"
    try Data("out\nerr\n".utf8).write(to: URL(fileURLWithPath: log))
    let runtime = FixtureRuntime()
    await runtime.useLog(log)
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let created = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=streams",
            body: JSON.object(["Image": "alpine:3.22"]).data()))
    #expect(created.status == 201)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    func logs(_ query: String) async throws -> (status: String, body: Data) {
        let result = try await ProcessRunner(binary: "/usr/bin/curl").run(
            [
                "--silent", "--show-error", "--unix-socket", server.socket, "--write-out", "\n%{http_code}",
                "http://localhost/v1.45/containers/streams/logs?" + query,
            ], timeout: .seconds(10))
        let newline = try #require(result.stdout.lastIndex(of: 10))
        return (String(decoding: result.stdout[(newline + 1)...], as: UTF8.self), Data(result.stdout[..<newline]))
    }
    do {
        for query in ["stdout=1&stderr=1", "stdout=1&stderr=0", "stderr=0&stdout=1&timestamps=0&follow=0&tail=all"] {
            let response = try await logs(query)
            #expect(response.status == "200", "\(query)")
            #expect(response.body == logFrame(1, "out\nerr\n"), "\(query)")
        }
        // docker-py's `container.logs(stdout=False)`.
        for query in ["stderr=1&stdout=0&timestamps=0&follow=0&tail=all", "stderr=1", "stderr=1&tail=1"] {
            let response = try await logs(query)
            #expect(response.status == "200", "\(query)")
            #expect(response.body.isEmpty, "\(query)")
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
