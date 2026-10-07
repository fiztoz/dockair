import Foundation
import NIOCore
import NIOHPACK
import NIOHTTP2
import Synchronization

private let fileSendMethod = "/moby.filesync.v1.FileSend/DiffCopy"
private let solveMethod = "/moby.buildkit.v1.Control/Solve"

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
        try await checkBuildKit(runtime)
        let runtime = runtime
        let exports = buildKitExports
        let images = buildKitImages
        let parent = store.directory
        var response = Response { connection in
            defer { withExtendedLifetime(lease) {} }
            if session {
                try await dockerBuildKitSession(
                    connection, runtime: runtime, exports: exports, images: images, request: request,
                    importImage: { data in
                        let (workspace, archive) = try await prepareImageArchive(data, parent: parent)
                        defer { withExtendedLifetime(workspace) {} }
                        let references = try await withTimeout(.seconds(300)) {
                            try await runtime.loadImages(from: archive)
                        }
                        guard !references.isEmpty else { throw APIError(502, "native image loader returned no images") }
                        for reference in references { await self.emit("image", "build", reference) }
                        return try await runtime.image(references[0])["configuration"]["descriptor"]
                    })
            } else {
                try await dockerBuildKitControl(connection, runtime: runtime, exports: exports, images: images)
            }
        }
        response.headers["Upgrade"] = "h2c"
        return response
    }
}

private func dockerBuildKitControl(
    _ connection: DuplexConnection, runtime: any ContainerRuntime, exports: BuildKitExports, images: BuildKitImages
) async throws {
    let streams = HTTPConnections(maxConnections: 128)
    let native = try await BuildKitLink.make(on: connection.output.channel.eventLoop, mode: .client, streams: streams)
    let frontend: BuildKitLink
    do {
        frontend = try await BuildKitLink.make(on: connection.output.channel.eventLoop, mode: .server, streams: streams)
        { rpc in
            try await forwardBuildKitRPC(rpc, to: native, exports: exports, images: images, runtime: runtime)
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
    session: String = "", importImage: (@Sendable (Data) async throws -> JSON)? = nil,
    images: BuildKitImages? = nil, runtime: (any ContainerRuntime)? = nil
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
                var archive = Data()
                var ended = headers.endStream
                while !ended, let frame = try await iterator.next() {
                    if let data = try buildKitPayload(frame) {
                        for message in try messages.append(data) {
                            let bytes = try BuildKitMessages.unwrap(message)
                            guard bytes.count <= maxBuildBytes - archive.count else {
                                throw APIError(413, "BuildKit image archive exceeds 512 MiB")
                            }
                            archive.append(bytes)
                        }
                    }
                    ended = buildKitEnd(frame)
                }
                guard ended else { throw invalid("BuildKit image transfer ended before EOF") }
                try messages.finish()
                try Task.checkCancellation()
                let descriptor = try await importImage(archive)
                try await exports.imported(session, ref: ref, descriptor: descriptor)
                try await buildKitStatus(output)
            } catch { try await buildKitStatus(output, error: error) }
            try await rpc.channel.closeFuture.get()
            return
        }
        var exportSession: String?
        var imageSession: String?
        let responseStarted = Mutex(false)
        do {
            var initial: [HTTP2Frame.FramePayload] = [first]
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
                var original = received[0]
                if frontend, let images {
                    original = try await images.rewriteFrontend(
                        original, path: path,
                        buildRef: headers.headers.first(name: "buildkit-controlapi-buildid") ?? "")
                } else if let images, let runtime {
                    let (rewritten, registered) = try await images.rewrite(original, images: runtime.images())
                    original = rewritten
                    imageSession = registered
                    if let registered { try await images.prepare(registered, runtime: runtime) }
                }
                if !frontend, let exports {
                    let (message, registered) = try await exports.rewrite(original)
                    original = message
                    exportSession = registered
                }
                initial = [first, buildKitData(BuildKitMessages.frame(original), end: true)]
            }
            let upstream = try await target.open()
            let prefix = initial
            let unary = (path == solveMethod && exports != nil) || frontend
            let adaptImageID = exportSession != nil
            let completedSession = exportSession
            try await upstream.executeThenClose { upstreamInput, upstreamOutput in
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { @Sendable in
                        var messages = BuildKitMessages()
                        for try await frame in upstreamInput {
                            if case .headers = frame { responseStarted.withLock { $0 = true } }
                            if path == "/moby.buildkit.v1.Control/ListWorkers" || adaptImageID,
                                let bytes = try buildKitPayload(frame)
                            {
                                for message in try messages.append(bytes) {
                                    let adapted: Data
                                    if let completedSession, let exports {
                                        let descriptor = try await exports.descriptor(completedSession)
                                        adapted = try dockerBuildKitImageID(message, descriptor: descriptor)
                                    } else {
                                        adapted = try dockerBuildKitWorkers(message)
                                    }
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
                    if !unary && !headers.endStream {
                        while let frame = try await iterator.next() {
                            try await upstreamOutput.write(frame)
                            if buildKitEnd(frame) { break }
                        }
                    }
                    try await group.waitForAll()
                }
            }
        } catch {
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
        await exports?.finish(exportSession)
        await images?.finish(imageSession)
        // AsyncChannel.write acknowledges enqueueing, not HTTP/2 delivery.
        // Wait for END_STREAM to drain under the peer's flow-control window;
        // executeThenClose otherwise sends CANCEL for buffered DATA frames.
        try await rpc.channel.closeFuture.get()
    }
}

private func dockerBuildKitSession(
    _ connection: DuplexConnection, runtime: any ContainerRuntime, exports: BuildKitExports, images: BuildKitImages,
    request: Request,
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
                rpc, to: client, exports: exports, session: session, importImage: importImage,
                images: images, runtime: runtime)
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
