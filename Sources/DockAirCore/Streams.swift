import Foundation
import Synchronization

struct ExecSession: Sendable {
    let id: String, container: ExecContainer, request: JSON
    var containerID: String { container.id }
    let console: ConsoleSession
    var started = false, running = false, completed = false
    var exitCode: Int32 = -1
}

extension Gateway {
    func logs(_ request: Request, ref: String) async throws -> Response {
        let pod = try await podMember(ref)
        let (record, native): (ContainerRecord, JSON?)
        if let pod {
            (record, native) = (pod.record, nil)
        } else {
            (record, native) = try await lookup(ref)
            guard native != nil else { throw missing("container", ref) }
        }
        for key in ["timestamps", "details"] where request.flag(key) { throw unsupported("log option \(key)") }
        try validateLogSince(request.value("since"), created: record.created)
        if !["", "0", "false"].contains(request.value("until")) { throw unsupported("log option until") }
        let tail: Int?
        if ["", "all", "-1"].contains(request.value("tail")) {
            tail = nil
        } else {
            guard let count = Int(request.value("tail")), count >= 0 else {
                throw invalid("tail must be all, -1 or a nonnegative integer")
            }
            tail = count
        }
        let follow = request.flag("follow")
        let stderr = request.flag("stderr")
        // Preserve the historical default for callers that omit both selectors.
        let stdout = request.flag("stdout") || !stderr
        if let pod {
            guard !follow else { throw unsupported("following logs of a Compose pod member") }
            let podStdout = request.query["stdout"] == nil ? !stderr : request.flag("stdout")
            guard podStdout || stderr else { throw invalid("select stdout or stderr for container logs") }
            return try await podLogs(pod, tail: tail, stdout: podStdout, stderr: stderr)
        }
        guard let native else { throw missing("container", ref) }
        let stopped = containerState(native) != "running"
        let runtime = runtime
        let tty = record.config["Tty"].bool
        return Response(
            contentType: "application/vnd.docker.raw-stream",
            headers: ["X-DockAir-Log-Streams": record.hasStreamLog(for: native) ? "separate" : "combined"]
        ) { output in
            let reader = try await self.logReader(record, native: native)
            defer { try? reader.handle.close() }
            if stopped && reader.separated {
                // Native wait may complete while a short-lived collector still holds the last bytes.
                while try reader.writerActive() {
                    if try await containerState(runtime.container(record.runtimeName)) == "running" { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            try reader.seek(lines: tail, snapshot: !follow)
            do {
                try await reader.copy(to: output, stdout: stdout, stderr: stderr, tty: tty) {
                    if !follow { return false }
                    let snapshot: JSON?
                    do { snapshot = try await runtime.container(record.runtimeName) } catch {
                        guard runtimeError(error).status == 404 else { throw error }
                        snapshot = nil
                    }
                    if containerState(snapshot) == "running" { return true }
                    return try reader.writerActive()
                }
            } catch {
                if !Task.isCancelled {
                    let data = Data("DockAir: \(error)\n".utf8)
                    if tty { try? await output.write(data) } else { try? await output.frame(2, data) }
                }
            }
        }
    }

    func execCreate(_ request: Request, ref: String) async throws -> Response {
        var q = try request.json()
        try checkFields(
            q,
            allowed: [
                "Cmd", "Env", "User", "WorkingDir", "AttachStdin", "AttachStdout", "AttachStderr", "Tty", "Privileged",
                "DetachKeys", "ConsoleSize", "containerId", "Container",
            ])
        try validateTypes(
            q, strings: ["User", "WorkingDir", "DetachKeys", "containerId", "Container"],
            bools: ["AttachStdin", "AttachStdout", "AttachStderr", "Tty", "Privileged"], arrays: ["ConsoleSize"],
            stringArrays: ["Cmd", "Env"])
        guard let command = q["Cmd"].strings.first, !command.isEmpty else { throw invalid("exec requires a command") }
        if q["Privileged"].bool { throw unsupported("privileged exec") }
        _ = try parseDetachKeys(q["DetachKeys"].string)
        if q["ConsoleSize"] != .null { try validateConsoleSize(q["ConsoleSize"]) }
        try validateEnvironment(q["Env"].strings, workingDirectory: q["WorkingDir"].string)
        let container = try await execContainer(ref)
        // docker-java (Testcontainers for Java) repeats the path's container as `containerId` and
        // docker-py as `Container`; Moby's decoder ignores both. A copy naming another container
        // is refused.
        let copies = ["containerId", "Container"]
        for key in copies {
            let named = q[key].string
            if !named.isEmpty, named != ref, (try? await execContainer(named))?.id != container.id {
                throw invalid("body \(key) must name the exec path's container")
            }
        }
        q = .object(q.object.filter { !copies.contains($0.key) })
        if execs.count >= 1024 {
            execs = execs.filter { !$0.value.completed }
            guard execs.count < 1024 else { throw APIError(503, "too many pending exec sessions") }
        }
        let id = newID()
        execs[id] = ExecSession(
            id: id, container: container, request: q,
            console: try ConsoleSession(
                openStdin: q["AttachStdin"].bool, size: q["Tty"].bool ? q["ConsoleSize"] : .null))
        emitExec("exec_create", containerID: container.id, execID: id)
        return try Response(201, json: ["Id": .string(id)])
    }

    func execInspect(_ id: String) throws -> Response {
        guard let session = execs[id] else { throw missing("exec", id) }
        return try Response(json: [
            "ID": .string(id), "ContainerID": .string(session.containerID),
            "Running": .bool(session.running), "ExitCode": .integer(Int64(session.exitCode)), "Pid": 0,
            "OpenStdin": .bool(session.request["AttachStdin"].bool),
            "OpenStdout": .bool(session.request["AttachStdout"].bool),
            "OpenStderr": .bool(session.request["AttachStderr"].bool),
            "ProcessConfig": [
                "entrypoint": session.request["Cmd"].array.first ?? "",
                "arguments": .array(Array(session.request["Cmd"].array.dropFirst())),
                "tty": .bool(session.request["Tty"].bool), "privileged": false,
                "user": .string(session.request["User"].string),
            ],
        ])
    }

    func execStart(_ request: Request, id: String) async throws -> Response {
        let q = try request.json()
        // Dockerode also serializes its client-side transport hints. Actual
        // guest stdin attachment remains fixed by the exec creation request.
        try checkFields(q, allowed: ["Detach", "Tty", "ConsoleSize", "stdin", "hijack"])
        try validateTypes(q, bools: ["Detach", "Tty", "stdin", "hijack"], arrays: ["ConsoleSize"])
        guard var session = execs[id] else { throw missing("exec", id) }
        if session.started { throw conflict("exec session has already started") }
        // There is no transport (or later exec-attach endpoint) to service this
        // pipe. Reject rather than leave a detached command waiting for stdin.
        if q["Detach"].bool, session.request["AttachStdin"].bool {
            throw unsupported("detached exec with AttachStdin")
        }
        // ExecCreate selects the guest terminal. ExecStart independently selects
        // the wire format. Compose uses raw output for hooks of a TTY service
        // even though the hook process itself uses pipes.
        let rawOutput = q["Tty"].bool
        if q["ConsoleSize"] != .null {
            try validateConsoleSize(q["ConsoleSize"])
            let size = q["ConsoleSize"].array
            if rawOutput, session.request["Tty"].bool, size[0].int > 0, size[1].int > 0 {
                try await session.console.resize(height: UInt16(size[0].int), width: UInt16(size[1].int))
            }
        }
        try await verifyExecContainer(session)
        session.started = true
        execs[id] = session
        let current = session
        if q["Detach"].bool {
            // handle already owns the POST mutation gate. Never call the
            // upgrade-only beginExec wrapper here: it would acquire it twice.
            try await beginExecLocked(current, output: nil)
            return Response(200)
        }
        let keys = try parseDetachKeys(session.request["DetachKeys"].string)
        return Response(upgrade: { connection in
            try Task.checkCancellation()
            let frames = ExecOutput(discardOnClose: current.request["Tty"].bool)
            do {
                try await self.beginExec(current, output: frames)
                try await connection.bridge(
                    console: current.request["AttachStdin"].bool ? current.console : nil,
                    detachKeys: current.request["Tty"].bool ? keys : [], closeStdin: true,
                    closeOnDisconnect: !current.request["Tty"].bool
                ) { output in
                    for try await frame in frames.stream {
                        if rawOutput {
                            try await output.write(frame.data)
                        } else {
                            try await output.frame(frame.stream, frame.data)
                        }
                        await frames.delivered(frame.delivery)
                    }
                }
            } catch {
                await frames.close()
                throw error
            }
            await frames.close()
        })
    }
    private func verifyExecContainer(_ session: ExecSession) async throws {
        switch session.container {
        case .stock(let id, let runtimeName):
            guard let record = store.snapshot().containers[id], record.runtimeName == runtimeName else {
                throw missing("container", id)
            }
            let native = try await runtime.container(runtimeName)
            guard native["configuration"]["labels"]["io.dockair.id"].string == id else {
                throw conflict("exec container ownership changed")
            }
            guard containerState(native) == "running" else { throw conflict("container is not running") }
        case .pod:
            guard try await execContainer(session.containerID) == session.container else {
                throw missing("container", session.containerID)
            }
        }
    }

    /// Revalidate after the HTTP upgrade and serialize native startup with
    /// deletion. The long-running exec releases the gate once startup completes.
    func beginExec(_ current: ExecSession, output: ExecOutput)
        async throws
    {
        await mutations.acquire()
        defer { mutations.release() }
        try await beginExecLocked(current, output: output)
    }

    /// The caller owns the mutation gate. A nil output means detached: drain
    /// without any frame queue, and require a positive native startup result.
    private func beginExecLocked(_ current: ExecSession, output: ExecOutput?) async throws {
        try Task.checkCancellation()
        guard !closing else { throw APIError(503, "gateway is stopping") }
        guard let session = execs[current.id] else { throw missing("exec", current.id) }
        guard session.started, !session.running, !session.completed else {
            throw conflict("exec session cannot be started")
        }
        try await verifyExecContainer(current)
        try Task.checkCancellation()
        guard !closing else { throw APIError(503, "gateway is stopping") }
        execs[current.id]?.running = true
        emitExec("exec_start", containerID: current.containerID, execID: current.id)
        let (starts, started) = AsyncStream<Result<Void, APIError>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        // This task retains the startup wait even if the HTTP client disconnects.
        let startup = Task { await starts.first(where: { _ in true }) }
        let task = Task {
            defer { started.finish() }
            let processStarted = Mutex(false)
            let code: Int32
            do {
                code = try await executeSession(
                    current, stdin: current.console.stdin,
                    started: {
                        processStarted.withLock { $0 = true }
                        await current.console.connected($0)
                        started.yield(.success(()))
                        started.finish()
                    }
                ) { stream, data in
                    try Task.checkCancellation()
                    if let output { try await output.write(stream, data) }
                }
                // A runtime that returns without its started notification must
                // not produce a false detached HTTP success.
                started.yield(.failure(APIError(502, "runtime did not report exec startup")))
                started.finish()
            } catch {
                // Moby reports 126 for a process that could not start, such as a
                // missing executable, and writes the error to stdout (daemon/exec.go,
                // postContainerExecStart). Later failures are the gateway's own.
                let startupFailed = !processStarted.withLock { $0 } && !Task.isCancelled
                code = startupFailed ? 126 : 125
                // Release startup before an attached diagnostic can wait for
                // the socket consumer. Detached callers receive the HTTP error.
                started.yield(.failure(runtimeError(error)))
                started.finish()
                if let output { try? await output.write(startupFailed ? 1 : 2, Data("DockAir: \(error)\n".utf8)) }
            }
            await current.console.finish()
            self.finishExec(current.id, code: code)
            if let output { await output.close() }
            self.execTasks.removeValue(forKey: current.id)
        }
        execTasks[current.id] = task
        let result = await withTaskCancellationHandler {
            await startup.value
        } onCancel: {
            task.cancel()
        }
        // Retain the gate until cancellation cleanup completes, subject to the
        // existing native runtime's cooperation. Closing may begin while we
        // await startup even though closeStreams is waiting for this gate.
        if Task.isCancelled || closing {
            task.cancel()
            if let output { await output.close() }
            await task.value
            try Task.checkCancellation()
            throw APIError(503, "gateway is stopping")
        }
        if output == nil {
            guard let result else {
                await task.value
                throw APIError(502, "runtime did not report exec startup")
            }
            if case .failure(let error) = result {
                await task.value
                throw error
            }
        }
    }

    /// Called under the mutation gate after native deletion. Drain cancellation
    /// before the container name can be reused by another creation request.
    func removeExecs(container: String) async {
        let sessions = execs.values.filter { $0.containerID == container }
        let tasks = sessions.compactMap { execTasks.removeValue(forKey: $0.id) }
        for session in sessions { execs.removeValue(forKey: session.id) }
        for task in tasks { task.cancel() }
        for session in sessions { await session.console.finish() }
        for task in tasks { await task.value }
    }
    func resizeExec(_ request: Request, id: String) async throws -> Response {
        let size = try terminalSize(request)
        guard let session = execs[id] else { throw missing("exec", id) }
        guard session.request["Tty"].bool else { throw invalid("exec does not have a TTY") }
        try await session.console.resize(height: size.height, width: size.width)
        return Response(200)
    }
    private func finishExec(_ id: String, code: Int32) {
        guard let session = execs[id] else { return }
        execs[id]?.running = false
        execs[id]?.completed = true
        execs[id]?.exitCode = code
        emitExec("exec_die", containerID: session.containerID, execID: id, exitCode: code)
    }

    /// Actor.ID identifies the container; execID distinguishes sessions within it.
    /// Deliberately omit the command and environment from the action and attributes.
    private func emitExec(_ action: String, containerID: String, execID: String, exitCode: Int32? = nil) {
        let record = store.snapshot().containers[containerID]
        var attributes = record?.config["Labels"].object ?? [:]
        attributes["name"] = record.map { .string($0.name) }
        attributes["image"] = record?.config["Image"].optionalString.map(JSON.string)
        attributes["execID"] = .string(execID)
        attributes["exitCode"] = exitCode.map { .string(String($0)) }
        emit("container", action, containerID, labels: .object(attributes))
    }

    /// A completion describes the batch, not an individual resource. Emit only on the normal return path.
    func emitPruneCompletion(_ kind: String, reclaimed: Int64) {
        emit(kind, "prune", "", labels: ["reclaimed": .string(String(reclaimed))])
    }

    func emit(_ kind: String, _ action: String, _ id: String, labels: JSON = [:]) {
        let now = Date().timeIntervalSince1970
        let event: JSON = [
            "Type": .string(kind), "Action": .string(action),
            "Actor": ["ID": .string(id), "Attributes": labels.isEmpty ? [:] : labels],
            "scope": "local", "time": .integer(Int64(now)), "timeNano": .integer(Int64(now * 1_000_000_000)),
            "status": .string(action), "id": .string(id),
        ]
        eventHistory.record(event)
        for (id, subscriber) in subscribers where subscriber.include(event) {
            if case .dropped = subscriber.continuation.yield(event) {
                subscriber.continuation.finish()
                subscribers.removeValue(forKey: id)
            }
        }
    }
    func events(_ request: Request) throws -> Response {
        let feed = try openEvents(request)
        return Response(contentType: "application/json") { output in
            try await feed.run { try await output.json($0) }
        }
    }
    /// Synchronous on purpose: no `emit` can run between choosing the replayed
    /// history and subscribing for the live stream.
    func openEvents(_ request: Request, now: Date = Date()) throws -> EventFeed {
        let window = try EventWindow(since: request.value("since"), until: request.value("until"))
        let filters = try request.filters([
            "type", "event", "container", "network", "volume", "image", "label", "scope",
        ])
        let imageFilter = EventImageFilter(filters["image"])
        let actions = filters["event"]
        // Moby switches the entire event filter to prefix matching for these bare selectors.
        let prefixActions =
            actions?.contains { $0 == "health_status" || $0 == "exec_create" || $0 == "exec_start" } == true
        // Moby's resource selectors test the actor, not the event type. Each active key must match.
        let actorSelectors = ["container", "network", "volume"].compactMap { filters[$0] }.filter { !$0.isEmpty }
        let include: @Sendable (JSON) -> Bool = { event in
            matches(filters["type"], { $0 == event["Type"].string })
                && matches(actions) { value in
                    let action = event["Action"].string.utf8
                    return prefixActions ? action.starts(with: value.utf8) : action.elementsEqual(value.utf8)
                }
                && matches(filters["scope"], { $0 == event["scope"].string })
                && actorSelectors.allSatisfy { values in
                    let actor = event["Actor"]
                    return values.contains { prefix in
                        actor["ID"].string.utf8.starts(with: prefix.utf8)
                            || actor["Attributes"]["name"].string.utf8.starts(with: prefix.utf8)
                    }
                }
                && imageFilter.includes(event)
                && matchesLabels(event["Actor"]["Attributes"], filters["label"])
        }
        let replay = eventHistory.replay(window, where: include)
        let instant = EventTimestamp(now)
        if window.endsInPast(instant) { return EventFeed(replay: replay, live: nil, deadline: nil) }
        let id = newID()
        let (stream, continuation) = AsyncStream.makeStream(of: JSON.self, bufferingPolicy: .bufferingOldest(64))
        subscribers[id] = EventSubscriber(include: include, continuation: continuation)
        continuation.onTermination = { _ in Task { await self.unsubscribe(id) } }
        return EventFeed(
            replay: replay, live: .init(stream: stream, finish: { continuation.finish() }),
            deadline: window.remaining(instant))
    }
    private func unsubscribe(_ id: String) { subscribers.removeValue(forKey: id) }
}

struct ExecFrame: Sendable {
    let stream: UInt8
    let data: Data
    let delivery: Int
}

/// Scans backward with fixed-size buffers, even for a large log or a large tail count.
func seekTail(_ handle: FileHandle, lines: Int?, snapshotEnd: UInt64? = nil) throws {
    guard let lines else {
        try handle.seek(toOffset: 0)
        return
    }
    let end = try snapshotEnd ?? handle.seekToEnd()
    if lines == 0 || end == 0 { return try handle.seek(toOffset: end) }
    var cursor = end
    var seen = 0
    var first = true
    while cursor > 0 {
        try Task.checkCancellation()
        let start = cursor > 32768 ? cursor - 32768 : 0
        try handle.seek(toOffset: start)
        let data = try handle.read(upToCount: Int(cursor - start)) ?? Data()
        for index in data.indices.reversed() {
            if data[index] == 10 {
                if !(first && UInt64(index) + start + 1 == end) { seen += 1 }
                if seen == lines {
                    try handle.seek(toOffset: start + UInt64(index) + 1)
                    return
                }
            }
            first = false
        }
        cursor = start
    }
    try handle.seek(toOffset: 0)
}
