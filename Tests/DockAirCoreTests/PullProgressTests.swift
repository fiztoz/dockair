import Foundation
import Synchronization
import Testing

@testable import DockAirCore

@Test func nativePullCountersBecomeDockerProgress() throws {
    let tracker = PullProgressTracker()
    let first = try #require(tracker.update([.addTotalSize(1000), .addTotalItems(3), .addSize(200)]))
    #expect(first.docker["progressDetail"] == ["current": 200, "total": 1000])
    #expect(first.docker["status"].string == "Downloading (0/3 blobs)")
    let second = try #require(tracker.update([.addSize(50), .addItems(1)]))
    #expect(second.bytes == 250)
    #expect(second.blobs == 1)
    #expect(tracker.update([.setDescription("Pulling image")]) == nil)
    let reset = try #require(tracker.update([.setSize(0), .setItems(0), .setTotalSize(2000), .setTotalItems(4)]))
    #expect(reset == ImagePullProgress(bytes: 0, totalBytes: 2000, blobs: 0, totalBlobs: 4))
    #expect(ImagePullProgress().docker["progressDetail"] == .null)
}

@Test func pullProgressReachesClientBeforePullFinishes() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.holdImagePull()
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let captured = Mutex(Data())
    do {
        let code = try await ProcessRunner(binary: "/usr/bin/curl").stream(
            [
                "--silent", "--show-error", "--no-buffer", "--unix-socket", server.socket, "--request", "POST",
                "http://localhost/v1.45/images/create?fromImage=alpine&tag=3.22",
            ], timeout: .seconds(30)
        ) { stream, data in
            guard stream == 1 else { return }
            let receivedProgress = captured.withLock { buffer in
                buffer.append(data)
                return String(decoding: buffer, as: UTF8.self).contains("\"progressDetail\"")
            }
            // A buffered-until-complete response deadlocks here and fails the deadline. The deadline only bounds
            // that regression: a loaded full suite has pushed this spawn-and-round-trip past 3 s.
            if receivedProgress { await runtime.releaseImagePull() }
        }
        #expect(code == 0)
        let lines = try captured.withLock { buffer in
            try buffer.split(separator: 10).map { try JSON.decode(Data($0)) }
        }
        let updates = lines.filter { $0["progressDetail"] != .null }
        #expect(updates.first?["progressDetail"]["current"].int == 250)
        #expect(updates.last?["progressDetail"]["current"].int == 1000)
        #expect(lines.contains { $0["status"].string == "Pull complete" })
        #expect(lines.last?["status"].string == "Status: Image is up to date for alpine:3.22")
        await server.stop()
    } catch {
        await runtime.releaseImagePull()
        await server.stop()
        throw error
    }
}
