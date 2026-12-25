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

/// Without a login and `--platform`, a pull first asks for the image's platforms.
@Test func pullGivesUpWhenTheRegistryDoesNotNameThePlatforms() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.silenceRegistry()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    await #expect(throws: PullStalled.self) {
        _ = try await gateway.transferImage(
            "alpine:3.22", platform: "", credentials: nil, stallLimit: .milliseconds(500)
        ) { _ in }
    }
    #expect(await runtime.pullPlatforms.isEmpty)
}

/// A suspended `docker pull` reads nothing. That must neither hold up the transfer nor look like a stall.
@Test func pullProgressDoesNotWaitForItsClient() async throws {
    let (reads, client) = AsyncStream.makeStream(of: Void.self)
    let value = try await withPullProgress("alpine", stallLimit: .seconds(20)) { _ in
        for await _ in reads {}
    } _: { update in
        for _ in 0..<3 { await update([.addSize(1)]) }
        client.finish()
        return 42
    }
    #expect(value == 42)
}
