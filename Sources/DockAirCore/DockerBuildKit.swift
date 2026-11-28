import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import Synchronization

private let fileSendMethod = "/moby.filesync.v1.FileSend/DiffCopy"
private let solveMethod = "/moby.buildkit.v1.Control/Solve"
private let statusMethod = "/moby.buildkit.v1.Control/Status"
private let pruneMethod = "/moby.buildkit.v1.Control/Prune"

/// buildx opens a build's Status stream beside its Solve, and BuildKit waits
/// only six seconds for that solve before answering `no such job`. DockAir
/// rewrites each Solve before forwarding it, so a Status is held until its
/// Solve has been forwarded or has failed. A Status whose Solve never arrives
/// is forwarded after a grace period, for clients that follow existing builds.
/// BuildKit itself registers the job only after the Solve resolves its session
/// and exporters, so a Status that still misses a running Solve is retried.
actor BuildKitSolveOrder {
    private var pending: Set<String> = []
    private var active: Set<String> = []
    private var finished: [String] = []
    func solving(_ ref: String) {
        pending.insert(ref)
        active.insert(ref)
    }
    func completed(_ ref: String) { active.remove(ref) }
    func running(_ ref: String) -> Bool { active.contains(ref) }
    func forwarded(_ ref: String) {
        pending.remove(ref)
        finished.append(ref)
        if finished.count > 1024 { finished.removeFirst(finished.count - 1024) }
    }
    func awaitSolve(_ ref: String, grace: Duration = .seconds(10)) async {
        let deadline = ContinuousClock.now.advanced(by: grace)
        while !Task.isCancelled, !finished.contains(ref) {
            if !pending.contains(ref), ContinuousClock.now >= deadline { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// A Status whose job is not registered yet ends before any progress with
/// NotFound and BuildKit's `no such job` message.
func buildKitMissingJob(_ frames: [HTTP2Frame.FramePayload]) -> Bool {
    frames.contains { frame in
        guard case .headers(let headers) = frame else { return false }
        let message = headers.headers.first(name: "grpc-message") ?? ""
        return headers.headers.first(name: "grpc-status") == "5"
            && (message.removingPercentEncoding ?? message).contains("no such job")
    }
}

/// Control.Solve and Control.Status both carry the build ref in field 1.
func buildKitRef(_ message: Data) -> String {
    (try? BuildKitField.parse(message))?.first { $0.number == 1 && $0.wire == 2 }?.string ?? ""
}

extension Gateway {
    func dockerBuildKit(_ request: Request, session: Bool) async throws -> Response {
        guard request.body.isEmpty, request.query.isEmpty else {
            throw invalid("BuildKit upgrade must have no body or query")
        }
        guard request.headers["upgrade"]?.lowercased() == "h2c" else {
            throw invalid("BuildKit requires an h2c upgrade")
        }
        let sessionID = request.headers["x-docker-expose-session-uuid"] ?? ""
        if session {
            guard !sessionID.isEmpty, sessionID.utf8.count <= 256 else { throw invalid("invalid BuildKit session ID") }
        }
        let lease = try buildKitCapacity.acquire(session: session ? sessionID : nil)
        let runner = buildRunner
        try await buildKitStarter.ensure(runtime, protectDefaultBridge: anchorDefaultNetwork) {
            let result = try await runner.run(["builder", "start"], timeout: .seconds(600))
            guard result.code == 0 else {
                let reason = String(decoding: result.stderr.suffix(2048), as: UTF8.self)
                throw APIError(503, "native BuildKit builder failed to start: \(reason)")
            }
        }
        let runtime = runtime
        let exports = buildKitExports
        let images = buildKitImages
        let solves = buildKitSolves
        let parent = store.directory
        var response = Response { connection in
            defer { withExtendedLifetime(lease) {} }
            if session {
                try await dockerBuildKitSession(
                    connection, runtime: runtime, exports: exports, images: images, request: request,
                    exportSpool: parent,
                    importImage: { data in
                        let images = try await loadImageExport(data, parent: parent, runtime: runtime)
                        try await self.recordImageUpdates(images)
                        for image in images { await self.emit("image", "build", image.reference) }
                        if let descriptor = images[0].descriptor { return descriptor }
                        return try await runtime.image(images[0].reference)["configuration"]["descriptor"]
                    })
            } else {
                try await dockerBuildKitControl(
                    connection, runtime: runtime, exports: exports, images: images, solves: solves)
            }
        }
        response.headers["Upgrade"] = "h2c"
        return response
    }
}

private func dockerBuildKitControl(
    _ connection: DuplexConnection, runtime: any ContainerRuntime, exports: BuildKitExports, images: BuildKitImages,
    solves: BuildKitSolveOrder
) async throws {
    let streams = HTTPConnections(maxConnections: 128)
    let native = try await BuildKitLink.make(on: connection.output.channel.eventLoop, mode: .client, streams: streams)
    let frontend: BuildKitLink
    do {
        frontend = try await BuildKitLink.make(on: connection.output.channel.eventLoop, mode: .server, streams: streams)
        { rpc in
            try await forwardBuildKitRPC(
                rpc, to: native, exports: exports, images: images, runtime: runtime, solves: solves)
        }
    } catch {
        await native.close()
        streams.beginShutdown()
        await streams.waitUntilDrained()
        throw error
    }
    try await runBuildKitLinks(
        [native, frontend], streams: streams,
        operations: [
            { try await bridgeBuildKit(runtime, connection: native.raw) },
            { try await relayBuildKitBytes(connection, frontend.raw) },
        ])
}

func forwardBuildKitRPC(
    _ rpc: BuildKitRPC, to target: BuildKitLink, exports: BuildKitExports?,
    session: String = "", exportSpool: String = NSTemporaryDirectory(),
    importImage: (@Sendable (Data) async throws -> JSON)? = nil,
    images: BuildKitImages? = nil, runtime: (any ContainerRuntime)? = nil, solves: BuildKitSolveOrder? = nil
) async throws {
    try await rpc.executeThenClose { input, output in
        var iterator = input.makeAsyncIterator()
        guard let first = try await iterator.next(), case .headers(let headers) = first else {
            throw invalid("BuildKit RPC has no headers")
        }
        let path = headers.headers.first(name: ":path") ?? ""
        let exporter = headers.headers.first(name: "buildkit-attachable-exporter-id") ?? ""
        let contentStoreID = headers.headers.first(name: "buildkit-attachable-store-id") ?? ""
        // OCI session stores are namespaced by BuildKit's content client.
        let storeID = contentStoreID.hasPrefix("oci:") ? String(contentStoreID.dropFirst(4)) : contentStoreID
        let frontend =
            images != nil
            && ["Solve", "ResolveSourceMeta", "ResolveImageConfig"].contains(
                String(path.dropFirst(buildKitFrontendPrefix.count)))
            && path.hasPrefix(buildKitFrontendPrefix)
        if path.hasPrefix(buildKitContentPrefix), let images, let runtime, await images.owns(storeID) {
            try await output.write(
                .headers(
                    .init(
                        headers: HPACKHeaders([
                            (":status", "200"), ("content-type", "application/grpc"),
                        ]))))
            do {
                var messages = BuildKitMessages(limit: 65536)
                var received: [Data] = []
                var ended = headers.endStream
                while !ended, let frame = try await iterator.next() {
                    if let data = try buildKitPayload(frame) { received += try messages.append(data) }
                    guard received.count <= 1 else { throw invalid("native content request is unary") }
                    ended = buildKitEnd(frame)
                }
                try messages.finish()
                guard ended, received.count == 1 else { throw invalid("native content request needs one message") }
                try await serveBuildKitContent(
                    path: path, message: received[0], output: output, images: images,
                    session: session, storeID: storeID, runtime: runtime)
                try await buildKitStatus(output)
            } catch { try await buildKitStatus(output, error: error) }
            try await rpc.channel.closeFuture.get()
            return
        }
        if path == fileSendMethod, let exports, let importImage,
            await exports.contains(session, exporter: exporter)
        {
            try await output.write(
                .headers(
                    .init(
                        headers: HPACKHeaders([
                            (":status", "200"), ("content-type", "application/grpc"),
                        ]))))
            do {
                let ref = try await exports.claim(session, exporter: exporter)
                guard let ref else { throw conflict("image build ended before transfer") }
                var messages = BuildKitMessages(limit: 4 << 20)
                // Spooled to disk and mapped back, so a large image never sits in memory.
                let spool = try ArchiveWorkspace(parent: exportSpool)
                let path = spool.directory + "/export.tar"
                guard
                    FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
                else { throw APIError(500, "cannot stage the BuildKit image archive") }
                let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
                var written = 0
                var ended = headers.endStream
                do {
                    while !ended, let frame = try await iterator.next() {
                        if let data = try buildKitPayload(frame) {
                            for message in try messages.append(data) {
                                let bytes = try BuildKitMessages.unwrap(message)
                                guard bytes.count <= maxImageArchiveBytes - written else {
                                    throw APIError(413, "BuildKit image archive exceeds 32 GiB")
                                }
                                try file.write(contentsOf: bytes)
                                written += bytes.count
                            }
                        }
                        ended = buildKitEnd(frame)
                    }
                    try file.close()
                } catch {
                    try? file.close()
                    throw error
                }
                guard ended else { throw invalid("BuildKit image transfer ended before EOF") }
                try messages.finish()
                try Task.checkCancellation()
                let archive = try Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped)
                let descriptor = try await importImage(archive)
                withExtendedLifetime(spool) {}
                try await exports.imported(session, ref: ref, descriptor: descriptor)
                try await buildKitStatus(output)
            } catch { try await buildKitStatus(output, error: error) }
            try await rpc.channel.closeFuture.get()
            return
        }
        var exportSession: String?
        var imageSession: String?
        var solveRef = ""
        var jobRef = ""
        let buildID = headers.headers.first(name: "buildkit-controlapi-buildid") ?? ""
        let responseStarted = Mutex(false)
        do {
            var initial: [HTTP2Frame.FramePayload] = [first]
            var requestEnded = headers.endStream
            if (path == solveMethod && exports != nil) || frontend {
                var messages = BuildKitMessages()
                var received: [Data] = []
                var ended = headers.endStream
                while !ended, let frame = try await iterator.next() {
                    if let bytes = try buildKitPayload(frame) { received += try messages.append(bytes) }
                    ended = buildKitEnd(frame)
                    guard received.count <= 1 else { throw invalid("Solve is a unary RPC") }
                }
                try messages.finish()
                guard ended, received.count == 1 else { throw invalid("Solve needs exactly one message") }
                if path == solveMethod, let solves {
                    solveRef = buildKitRef(received[0])
                    if !solveRef.isEmpty { await solves.solving(solveRef) }
                }
                var original = received[0]
                if frontend, let images {
                    original = try await images.rewriteFrontend(
                        original, path: path,
                        buildRef: buildID)
                } else if let images, let runtime {
                    let (rewritten, registered) = try await images.rewrite(original, images: runtime.images())
                    original = rewritten
                    imageSession = registered
                    if let registered { try await images.prepare(registered, runtime: runtime) }
                }
                if !frontend, let exports {
                    let (message, registered) = try await exports.rewrite(original) {
                        try await buildKitWorkerDirectPush(target)
                    }
                    original = message
                    exportSession = registered
                }
                initial = [first, buildKitData(BuildKitMessages.frame(original), end: true)]
                requestEnded = true
                if frontend { jobRef = buildID }
            } else if path == statusMethod, solves != nil {
                var messages = BuildKitMessages()
                var request: Data?
                while request == nil, !requestEnded, let frame = try await iterator.next() {
                    initial.append(frame)
                    if let bytes = try buildKitPayload(frame) { request = try messages.append(bytes).first }
                    requestEnded = buildKitEnd(frame)
                }
                jobRef = request.map(buildKitRef) ?? ""
            } else if solves != nil, !buildID.isEmpty, path.hasPrefix(buildKitFrontendPrefix),
                path != buildKitFrontendPrefix + "ExecProcess"
            {
                // Other bridge calls are unary; buffer them so they can be retried.
                var size = 0
                while !requestEnded, let frame = try await iterator.next() {
                    size += try buildKitPayload(frame)?.count ?? 0
                    guard size <= 16 << 20 else { throw invalid("BuildKit bridge request exceeds 16 MiB") }
                    initial.append(frame)
                    requestEnded = buildKitEnd(frame)
                }
                jobRef = buildID
            }
            if !jobRef.isEmpty, let solves {
                await solves.awaitSolve(jobRef)
                if requestEnded {
                    // Hold the response until it carries data, so a missing job
                    // can be asked again while its Solve still runs.
                    let prefix = initial
                    let ref = jobRef
                    while true {
                        let upstream = try await target.open()
                        let retry = try await upstream.executeThenClose { upstreamInput, upstreamOutput in
                            for frame in prefix { try await upstreamOutput.write(frame) }
                            var held: [HTTP2Frame.FramePayload] = []
                            for try await frame in upstreamInput {
                                if responseStarted.withLock({ $0 }) {
                                    try await output.write(frame)
                                } else if case .data = frame {
                                    responseStarted.withLock { $0 = true }
                                    for frame in held + [frame] { try await output.write(frame) }
                                } else {
                                    held.append(frame)
                                }
                                if buildKitEnd(frame) { break }
                            }
                            if !responseStarted.withLock({ $0 }) {
                                if buildKitMissingJob(held), await solves.running(ref) { return true }
                                responseStarted.withLock { $0 = true }
                                for frame in held { try await output.write(frame) }
                            }
                            return false
                        }
                        if !retry { break }
                        try await Task.sleep(for: .milliseconds(250))
                    }
                    try await rpc.channel.closeFuture.get()
                    return
                }
            }
            let upstream = try await target.open()
            let prefix = initial
            let unary = (path == solveMethod && exports != nil) || frontend
            let completedSession = exportSession
            let forwardedRef = solveRef
            let streamEnded = requestEnded
            try await upstream.executeThenClose { upstreamInput, upstreamOutput in
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { @Sendable in
                        var messages = BuildKitMessages()
                        for try await frame in upstreamInput {
                            if case .headers = frame { responseStarted.withLock { $0 = true } }
                            if let completedSession, let exports,
                                let bytes = try buildKitPayload(frame)
                            {
                                for message in try messages.append(bytes) {
                                    let adapted = try await exports.solveResponse(message, session: completedSession)
                                    try await output.write(
                                        buildKitData(BuildKitMessages.frame(adapted)))
                                }
                                if buildKitEnd(frame) { try await output.write(buildKitData(Data(), end: true)) }
                            } else {
                                try await output.write(frame)
                            }
                            if buildKitEnd(frame) {
                                try messages.finish()
                                return
                            }
                        }
                    }
                    // A unary request ends before its response; keep reading until
                    // the server finishes, while cancellation drains both halves.
                    defer { group.cancelAll() }
                    for frame in prefix { try await upstreamOutput.write(frame) }
                    if !forwardedRef.isEmpty, let solves { await solves.forwarded(forwardedRef) }
                    if !unary && !streamEnded {
                        while let frame = try await iterator.next() {
                            try await upstreamOutput.write(frame)
                            if buildKitEnd(frame) { break }
                        }
                    }
                    try await group.waitForAll()
                }
            }
        } catch {
            if !solveRef.isEmpty, let solves {
                await solves.forwarded(solveRef)
                // The error response below can fail to a disconnected client,
                // so the solve must end before the writes are attempted.
                await solves.completed(solveRef)
            }
            await exports?.finish(exportSession)
            await images?.finish(imageSession)
            if !responseStarted.withLock({ $0 }) {
                try await output.write(
                    .headers(
                        .init(
                            headers: HPACKHeaders([
                                (":status", "200"), ("content-type", "application/grpc"),
                            ]))))
            }
            try await buildKitStatus(output, error: error)
        }
        if !solveRef.isEmpty, let solves { await solves.completed(solveRef) }
        await exports?.finish(exportSession)
        await images?.finish(imageSession)
        if path == pruneMethod, let runtime { scheduleBuilderTrim(runtime) }
        // AsyncChannel.write acknowledges enqueueing, not HTTP/2 delivery.
        // Wait for END_STREAM to drain under the peer's flow-control window;
        // executeThenClose otherwise sends CANCEL for buffered DATA frames.
        try await rpc.channel.closeFuture.get()
    }
}

/// Buildx sends the same push=true option with both kinds of worker but calls
/// Engine ImagePush after Solve only when *no* worker has the snapshotter label.
/// Probe the actual upstream for push requests, including after builder restarts.
func buildKitWorkerDirectPush(_ worker: BuildKitLink) async throws -> Bool {
    let rpc = try await worker.open()
    return try await rpc.executeThenClose { input, output in
        try await output.write(
            buildKitHeaders("/moby.buildkit.v1.Control/ListWorkers", metadata: [("grpc-timeout", "15S")]))
        try await output.write(buildKitData(BuildKitMessages.frame(Data()), end: true))
        var decoder = BuildKitMessages()
        var capable: Bool?
        var status: String?
        for try await frame in input {
            if case .headers(let header) = frame, let value = header.headers.first(name: "grpc-status") {
                status = value
            }
            if let bytes = try buildKitPayload(frame) {
                for message in try decoder.append(bytes) {
                    guard capable == nil else { throw APIError(502, "invalid BuildKit worker response") }
                    let workers = try BuildKitField.parse(message).filter { $0.number == 1 && $0.wire == 2 }
                    capable = try workers.contains { worker in
                        let labels = try BuildKitField.parse(worker.bytes).filter { $0.number == 2 && $0.wire == 2 }
                        return try labels.contains { label in
                            try BuildKitField.parse(label.bytes).last { $0.number == 1 }?.string
                                == "org.mobyproject.buildkit.worker.snapshotter"
                        }
                    }
                }
            }
            if buildKitEnd(frame) { break }
        }
        try decoder.finish()
        guard status == "0", let capable else { throw APIError(502, "BuildKit worker capabilities unavailable") }
        return capable
    }
}

private func dockerBuildKitSession(
    _ connection: DuplexConnection, runtime: any ContainerRuntime, exports: BuildKitExports, images: BuildKitImages,
    request: Request, exportSpool: String,
    importImage: @escaping @Sendable (Data) async throws -> JSON
) async throws {
    let streams = HTTPConnections(maxConnections: 128)
    let loop = connection.output.channel.eventLoop
    var links: [BuildKitLink] = []
    do {
        let native = try await BuildKitLink.make(on: loop, mode: .client, streams: streams)
        links.append(native)
        // Buildx serves gRPC on the reverse session; the adapter is its client.
        let client = try await BuildKitLink.make(on: loop, mode: .client, streams: streams)
        links.append(client)
        let session = request.headers["x-docker-expose-session-uuid"] ?? ""
        let reverse = try await BuildKitLink.make(on: loop, mode: .server, streams: streams) { rpc in
            try await forwardBuildKitRPC(
                rpc, to: client, exports: exports, session: session, exportSpool: exportSpool,
                importImage: importImage, images: images, runtime: runtime)
        }
        links.append(reverse)
        let sessionHeaders = request.headers.filter { $0.key.hasPrefix("x-docker-expose-session-") }
        var metadata: [(String, String)] = []
        for (key, value) in sessionHeaders {
            if key == "x-docker-expose-session-grpc-method" {
                metadata += value.split(separator: ",").map { (key, $0.trimmingCharacters(in: .whitespaces)) }
            } else {
                metadata.append((key, value))
            }
        }
        metadata.append(("x-docker-expose-session-grpc-method", fileSendMethod))
        for method in ["Info", "Read"] {
            metadata.append(("x-docker-expose-session-grpc-method", buildKitContentPrefix + method))
        }
        let headers = metadata
        try await runBuildKitLinks(
            links, streams: streams,
            operations: [
                { try await bridgeBuildKit(runtime, connection: native.raw) },
                { try await relayBuildKitBytes(connection, client.raw) },
                {
                    let rpc = try await native.open()
                    try await rpc.executeThenClose { input, output in
                        try await output.write(buildKitHeaders("/moby.buildkit.v1.Control/Session", metadata: headers))
                        try await withThrowingTaskGroup(of: Void.self) { group in
                            group.addTask {
                                var messages = BuildKitMessages(limit: 4 << 20)
                                for try await frame in input {
                                    if let bytes = try buildKitPayload(frame) {
                                        for message in try messages.append(bytes) {
                                            try await reverse.raw.output.write(BuildKitMessages.unwrap(message))
                                        }
                                    }
                                    if buildKitEnd(frame) { break }
                                }
                                try messages.finish()
                            }
                            group.addTask {
                                var iterator = reverse.raw.input.makeAsyncIterator()
                                while true {
                                    try Task.checkCancellation()
                                    reverse.raw.output.channel.read()
                                    guard let bytes = try await iterator.next() else { return }
                                    try await output.write(buildKitData(BuildKitMessages.bytes(bytes)))
                                }
                            }
                            defer { group.cancelAll() }
                            _ = try await group.next()
                        }
                    }
                },
            ])
    } catch {
        streams.beginShutdown()
        for link in links { await link.close() }
        await streams.waitUntilDrained()
        throw error
    }
}
