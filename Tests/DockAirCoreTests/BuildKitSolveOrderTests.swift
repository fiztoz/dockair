import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import NIOPosix
import Synchronization
import Testing

@testable import DockAirCore

private let solvePath = "/moby.buildkit.v1.Control/Solve"
private let statusPath = "/moby.buildkit.v1.Control/Status"
private let pingPath = "/moby.buildkit.v1.frontend.LLBBridge/Ping"

@Test func buildKitSolveOrderHoldsStatusUntilItsSolveIsForwarded() async throws {
    let solves = BuildKitSolveOrder()
    await solves.forwarded("done")
    // A forwarded job bypasses its grace period. An unknown job consumes its
    // own grace period, including when the parallel suite delays task resumption.
    let forwardedGrace = Duration.seconds(5)
    let forwardedDeadline = ContinuousClock.now.advanced(by: forwardedGrace)
    await solves.awaitSolve("done", grace: forwardedGrace)
    #expect(ContinuousClock.now < forwardedDeadline)
    let unknownGrace = Duration.milliseconds(50)
    let unknownDeadline = ContinuousClock.now.advanced(by: unknownGrace)
    await solves.awaitSolve("unknown", grace: unknownGrace)
    #expect(ContinuousClock.now >= unknownDeadline)
    await solves.solving("pending")
    let released = Mutex(false)
    let waiter = Task {
        await solves.awaitSolve("pending", grace: .milliseconds(10))
        released.withLock { $0 = true }
    }
    try await Task.sleep(for: .milliseconds(150))
    #expect(!released.withLock { $0 })
    await solves.forwarded("pending")
    await waiter.value
    #expect(released.withLock { $0 })
    #expect(buildKitRef(dockerSolve()) == "build-ref")
    #expect(buildKitRef(BuildKitField.encode([.string(1, "status-ref")])) == "status-ref")
    #expect(buildKitRef(Data([0xff])).isEmpty)
}

/// Image listing is paused to hold the Solve rewrite, as a loaded host does.
/// Without ordering, Status reaches BuildKit first and waits on its job clock.
@Test(arguments: [true, false])
func dockerBuildKitForwardsStatusAfterItsRewrittenSolve(ordered: Bool) async throws {
    let runtime = FixtureRuntime()
    await runtime.pauseImageListing()
    let exports = BuildKitExports()
    let images = BuildKitImages()
    let solves = ordered ? BuildKitSolveOrder() : nil
    let arrivals = Mutex<[String]>([])
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let streams = HTTPConnections(maxConnections: 16)
    let native = try await BuildKitLink.make(on: group.next(), mode: .client, streams: streams)
    let daemon = try await BuildKitLink.make(on: group.next(), mode: .server, streams: streams) { rpc in
        try await rpc.executeThenClose { input, output in
            for try await frame in input {
                if case .headers(let headers) = frame, let path = headers.headers.first(name: ":path") {
                    arrivals.withLock { $0.append(String(path.split(separator: "/").last ?? "")) }
                }
                if buildKitEnd(frame) { break }
            }
            try await output.write(
                .headers(.init(headers: HPACKHeaders([(":status", "200"), ("content-type", "application/grpc")]))))
            try await buildKitStatus(output)
            try await rpc.channel.closeFuture.get()
        }
    }
    let client = try await BuildKitLink.make(on: group.next(), mode: .client, streams: streams)
    let proxy = try await BuildKitLink.make(on: group.next(), mode: .server, streams: streams) { rpc in
        try await forwardBuildKitRPC(
            rpc, to: native, exports: exports, images: images, runtime: runtime, solves: solves)
    }
    let operation = Task {
        try await runBuildKitLinks(
            [client, proxy, native, daemon], streams: streams,
            operations: [
                { try await relayBuildKitBytes(client.raw, proxy.raw) },
                { try await relayBuildKitBytes(native.raw, daemon.raw) },
                {
                    try await withThrowingTaskGroup(of: Void.self) { calls in
                        let requests = [
                            (solvePath, dockerSolve()), (statusPath, BuildKitField.encode([.string(1, "build-ref")])),
                        ]
                        for (path, message) in requests {
                            calls.addTask {
                                let rpc = try await client.open()
                                try await rpc.executeThenClose { input, output in
                                    try await output.write(buildKitHeaders(path))
                                    try await output.write(buildKitData(BuildKitMessages.frame(message), end: true))
                                    for try await _ in input {}
                                }
                            }
                        }
                        try await calls.waitForAll()
                    }
                },
            ])
    }
    do {
        try await eventually { await runtime.imageListingPending }
        try await Task.sleep(for: .milliseconds(200))
        #expect(arrivals.withLock { $0 } == (ordered ? [] : ["Status"]))
        await runtime.releaseImageListing()
        try await operation.value
        #expect(arrivals.withLock { $0 } == (ordered ? ["Solve", "Status"] : ["Status", "Solve"]))
        try await group.shutdownGracefully()
    } catch {
        await runtime.releaseImageListing()
        operation.cancel()
        _ = try? await operation.value
        try? await group.shutdownGracefully()
        throw error
    }
}

/// BuildKit registers a job only after its Solve resolves the session, so a
/// Status or bridge call can still miss a running Solve; it is retried until
/// its response carries data.
@Test(arguments: [(false, true), (false, false), (true, true)])
func dockerBuildKitRetriesJobCallsWhileTheirSolveRuns(bridge: Bool, solveRunning: Bool) async throws {
    let probedPath = bridge ? pingPath : statusPath
    let runtime = FixtureRuntime()
    let exports = BuildKitExports()
    let images = BuildKitImages()
    let solves = BuildKitSolveOrder()
    let ref = solveRunning ? "build-ref" : "finished-ref"
    if !solveRunning {
        await solves.solving(ref)
        await solves.forwarded(ref)
        await solves.completed(ref)
    }
    let statusCalls = Mutex(0)
    let progress = Data("progress".utf8)
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let streams = HTTPConnections(maxConnections: 16)
    let native = try await BuildKitLink.make(on: group.next(), mode: .client, streams: streams)
    let daemon = try await BuildKitLink.make(on: group.next(), mode: .server, streams: streams) { rpc in
        try await rpc.executeThenClose { input, output in
            var path = ""
            for try await frame in input {
                if case .headers(let headers) = frame { path = headers.headers.first(name: ":path") ?? path }
                if buildKitEnd(frame) { break }
            }
            let ok = HPACKHeaders([(":status", "200"), ("content-type", "application/grpc")])
            if path == probedPath {
                let call = statusCalls.withLock {
                    $0 += 1
                    return $0
                }
                if call == 1 {
                    var missing = ok
                    missing.add(name: "grpc-status", value: "5")
                    let prefix = bridge ? "forwarding%20Ping:%20" : ""
                    missing.add(name: "grpc-message", value: prefix + "no%20such%20job%20\(ref)")
                    try await output.write(.headers(.init(headers: missing, endStream: true)))
                } else {
                    try await output.write(.headers(.init(headers: ok)))
                    try await output.write(buildKitData(BuildKitMessages.frame(progress)))
                    try await buildKitStatus(output)
                }
            } else {
                try await eventually { statusCalls.withLock { $0 } >= 2 }
                try await output.write(.headers(.init(headers: ok)))
                try await buildKitStatus(output)
            }
            try await rpc.channel.closeFuture.get()
        }
    }
    let client = try await BuildKitLink.make(on: group.next(), mode: .client, streams: streams)
    let proxy = try await BuildKitLink.make(on: group.next(), mode: .server, streams: streams) { rpc in
        try await forwardBuildKitRPC(
            rpc, to: native, exports: exports, images: images, runtime: runtime, solves: solves)
    }
    let statusResult = Mutex<(String?, Data)>((nil, Data()))
    try await runBuildKitLinks(
        [client, proxy, native, daemon], streams: streams,
        operations: [
            { try await relayBuildKitBytes(client.raw, proxy.raw) },
            { try await relayBuildKitBytes(native.raw, daemon.raw) },
            {
                try await withThrowingTaskGroup(of: Void.self) { calls in
                    let probe = bridge ? Data() : BuildKitField.encode([.string(1, ref)])
                    let requests = [(probedPath, probe)] + (solveRunning ? [(solvePath, dockerSolve())] : [])
                    for (path, message) in requests {
                        calls.addTask {
                            let rpc = try await client.open()
                            try await rpc.executeThenClose { input, output in
                                let metadata = path == pingPath ? [("buildkit-controlapi-buildid", ref)] : []
                                try await output.write(buildKitHeaders(path, metadata: metadata))
                                try await output.write(buildKitData(BuildKitMessages.frame(message), end: true))
                                var status: String?
                                var data = Data()
                                for try await frame in input {
                                    if let bytes = try buildKitPayload(frame) { data.append(bytes) }
                                    if case .headers(let headers) = frame {
                                        status = headers.headers.first(name: "grpc-status") ?? status
                                    }
                                }
                                if path == probedPath { statusResult.withLock { $0 = (status, data) } }
                            }
                        }
                    }
                    try await calls.waitForAll()
                }
            },
        ])
    let (status, data) = statusResult.withLock { $0 }
    #expect(status == (solveRunning ? "0" : "5"))
    #expect(data == (solveRunning ? BuildKitMessages.frame(progress) : Data()))
    #expect(statusCalls.withLock { $0 } == (solveRunning ? 2 : 1))
    try await group.shutdownGracefully()
}

/// Control: a solve that completes normally runs the shared cleanup, so an
/// active ref that survives the proxy is specific to a failed error response.
@Test func dockerBuildKitClearsSolveStateAfterNormalCompletion() async throws {
    let runtime = FixtureRuntime()
    let exports = BuildKitExports()
    let images = BuildKitImages()
    let solves = BuildKitSolveOrder()
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let streams = HTTPConnections(maxConnections: 16)
    let native = try await BuildKitLink.make(on: group.next(), mode: .client, streams: streams)
    let daemon = try await BuildKitLink.make(on: group.next(), mode: .server, streams: streams) { rpc in
        try await rpc.executeThenClose { input, output in
            for try await frame in input {
                if buildKitEnd(frame) { break }
            }
            try await output.write(
                .headers(.init(headers: HPACKHeaders([(":status", "200"), ("content-type", "application/grpc")]))))
            try await buildKitStatus(output)
            try await rpc.channel.closeFuture.get()
        }
    }
    let client = try await BuildKitLink.make(on: group.next(), mode: .client, streams: streams)
    let proxy = try await BuildKitLink.make(on: group.next(), mode: .server, streams: streams) { rpc in
        try await forwardBuildKitRPC(
            rpc, to: native, exports: exports, images: images, runtime: runtime, solves: solves)
    }
    try await runBuildKitLinks(
        [client, proxy, native, daemon], streams: streams,
        operations: [
            { try await relayBuildKitBytes(client.raw, proxy.raw) },
            { try await relayBuildKitBytes(native.raw, daemon.raw) },
            {
                let rpc = try await client.open()
                try await rpc.executeThenClose { input, output in
                    try await output.write(buildKitHeaders(solvePath))
                    try await output.write(buildKitData(BuildKitMessages.frame(dockerSolve()), end: true))
                    for try await _ in input {}
                    // The response has ended; the proxy tail must clear the
                    // solve before its handler exits.
                    try await eventually { await solves.running("build-ref") == false }
                }
            },
        ])
    #expect(await solves.running("build-ref") == false)
    let start = ContinuousClock.now
    await solves.awaitSolve("build-ref", grace: .seconds(60))
    #expect(ContinuousClock.now - start < .seconds(30))
    try await group.shutdownGracefully()
}

/// A client that disconnects after its Solve is registered must not leak the
/// solve's active state. The proxy cannot write the error response to a closed
/// stream, and that failed write must not skip the cleanup.
@Test func dockerBuildKitClearsSolveStateWhenClientDisconnectsMidSolve() async throws {
    let runtime = FixtureRuntime()
    // Park the rewrite just after the solve registers, so the disconnect lands
    // while the solve is still active.
    await runtime.pauseImageListing()
    let exports = BuildKitExports()
    let images = BuildKitImages()
    let solves = BuildKitSolveOrder()
    let cancelled = Mutex(false)
    let exited = Mutex(false)
    let responseFailed = Mutex(false)
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let streams = HTTPConnections(maxConnections: 16)
    let native = try await BuildKitLink.make(on: group.next(), mode: .client, streams: streams)
    let daemon = try await BuildKitLink.make(on: group.next(), mode: .server, streams: streams)
    let client = try await BuildKitLink.make(on: group.next(), mode: .client, streams: streams)
    let proxy = try await BuildKitLink.make(on: group.next(), mode: .server, streams: streams) { rpc in
        try await withTaskCancellationHandler {
            defer { exited.withLock { $0 = true } }
            do {
                try await forwardBuildKitRPC(
                    rpc, to: native, exports: exports, images: images, runtime: runtime, solves: solves)
            } catch {
                responseFailed.withLock { $0 = true }
                throw error
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }
    let operation = Task {
        try await runBuildKitLinks(
            [client, proxy, native, daemon], streams: streams,
            operations: [
                { try await relayBuildKitBytes(client.raw, proxy.raw) },
                { try await relayBuildKitBytes(native.raw, daemon.raw) },
                {
                    let rpc = try await client.open()
                    try await rpc.executeThenClose { input, output in
                        try await output.write(buildKitHeaders(solvePath))
                        // push=true makes the exporter rewrite fail once the
                        // parked image rewrite resumes.
                        let message = dockerSolve(attributes: [("push", "true")])
                        try await output.write(buildKitData(BuildKitMessages.frame(message), end: true))
                        // Registration precedes the park; disconnect only then.
                        try await eventually { await solves.running("build-ref") }
                    }
                    // Keep the fixture alive until the proxy handler has exited.
                    try await eventually { exited.withLock { $0 } }
                },
            ])
    }
    do {
        // The proxy's stream is closed before the parked rewrite resumes, so
        // its error response cannot be written.
        try await eventually { cancelled.withLock { $0 } }
        await runtime.releaseImageListing()
        try await operation.value
        #expect(exited.withLock { $0 })
        #expect(responseFailed.withLock { $0 }, "the closed stream must reject the proxy's error response")
        #expect(await solves.running("build-ref") == false)
        let released = Mutex(false)
        let gate = Task {
            await solves.awaitSolve("build-ref", grace: .seconds(5))
            released.withLock { $0 = true }
        }
        try await eventually { released.withLock { $0 } }
        gate.cancel()
        await gate.value
        try await group.shutdownGracefully()
    } catch {
        await runtime.releaseImageListing()
        operation.cancel()
        _ = try? await operation.value
        try? await group.shutdownGracefully()
        throw error
    }
}
