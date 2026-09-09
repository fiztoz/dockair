import Foundation

struct ExecSession: Sendable {
    let id: String, containerID: String, runtimeName: String, request: JSON
    let console: ConsoleSession
    var started = false, running = false
    var exitCode: Int32 = -1
}

extension Gateway {
    func logs(_ request: Request, ref: String) async throws -> Response {
        let (record, native) = try await lookup(ref)
        guard native != nil else { throw missing("container", ref) }
        for key in ["since", "until", "timestamps", "details"] where !["", "0", "false"].contains(request.value(key)) {
            throw unsupported("log option \(key)")
        }
        if !request.flag("stdout") && request.flag("stderr") {
            throw unsupported("stderr-only filtering; Apple Container logs combine stdout and stderr")
        }
        let tail: Int?
        if ["", "all"].contains(request.value("tail")) {
            tail = nil
        } else {
            guard let count = Int(request.value("tail")), count >= 0 else {
                throw invalid("tail must be all or a nonnegative integer")
            }
            tail = count
        }
        let runtime = runtime
        let runtimeName = record.runtimeName
        return Response(
            contentType: "application/vnd.docker.raw-stream", headers: ["X-DockAir-Log-Streams": "combined"]
        ) { output in
            let handle = try await runtime.logs(runtimeName)
            defer { try? handle.close() }
            try seekTail(handle, lines: tail)
            do {
                while true {
                    try Task.checkCancellation()
                    let data = try await readChunk(handle)
                    if !data.isEmpty {
                        if record.config["Tty"].bool {
                            try await output.write(data)
                        } else {
                            try await output.frame(1, data)
                        }
                        continue
                    }
                    if !request.flag("follow") { break }
                    let native = try await runtime.container(record.runtimeName)
                    if containerState(native) != "running" {
                        // Drain bytes written between the first EOF and the state query.
                        let remaining = try await readChunk(handle)
                        if !remaining.isEmpty {
                            if record.config["Tty"].bool {
                                try await output.write(remaining)
                            } else {
                                try await output.frame(1, remaining)
                            }
                            continue
                        }
                        break
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
            } catch {
                if !Task.isCancelled {
                    let data = Data("DockAir: \(error)\n".utf8)
                    if record.config["Tty"].bool {
                        try? await output.write(data)
                    } else {
                        try? await output.frame(2, data)
                    }
                }
            }
        }
    }

    func execCreate(_ request: Request, ref: String) async throws -> Response {
        let q = try request.json()
        try checkFields(
            q,
            allowed: [
                "Cmd", "Env", "User", "WorkingDir", "AttachStdin", "AttachStdout", "AttachStderr", "Tty", "Privileged",
                "DetachKeys", "ConsoleSize",
            ])
        try validateTypes(
            q, strings: ["User", "WorkingDir", "DetachKeys"],
            bools: ["AttachStdin", "AttachStdout", "AttachStderr", "Tty", "Privileged"], arrays: ["ConsoleSize"],
            stringArrays: ["Cmd", "Env"])
        guard let command = q["Cmd"].strings.first, !command.isEmpty else { throw invalid("exec requires a command") }
        if q["Privileged"].bool { throw unsupported("privileged exec") }
        _ = try parseDetachKeys(q["DetachKeys"].string)
        if q["ConsoleSize"] != .null { try validateConsoleSize(q["ConsoleSize"]) }
        try validateEnvironment(q["Env"].strings, workingDirectory: q["WorkingDir"].string)
        let (record, native) = try await lookup(ref)
        guard containerState(native) == "running" else { throw conflict("container is not running") }
        if execs.count >= 1024 {
            execs = execs.filter { !$0.value.started || $0.value.running }
            guard execs.count < 1024 else { throw APIError(503, "too many pending exec sessions") }
        }
        let id = newID()
        execs[id] = ExecSession(
            id: id, containerID: record.id, runtimeName: record.runtimeName, request: q,
            console: try ConsoleSession(
                openStdin: q["AttachStdin"].bool, size: q["Tty"].bool ? q["ConsoleSize"] : .null))
        return try Response(201, json: ["Id": .string(id)])
    }

    func execInspect(_ id: String) throws -> Response {
        guard let session = execs[id] else { throw missing("exec", id) }
        return try Response(json: [
            "ID": .string(id), "ContainerID": .string(session.containerID),
            "Running": .bool(session.running), "ExitCode": .integer(Int64(session.exitCode)), "Pid": 0,
            "OpenStdin": session.request["AttachStdin"], "OpenStdout": session.request["AttachStdout"],
            "OpenStderr": session.request["AttachStderr"],
            "ProcessConfig": [
                "entrypoint": session.request["Cmd"].array.first ?? "",
                "arguments": .array(Array(session.request["Cmd"].array.dropFirst())),
                "tty": session.request["Tty"], "privileged": false, "user": session.request["User"],
            ],
        ])
    }

    func execStart(_ request: Request, id: String) async throws -> Response {
        let q = try request.json()
        try checkFields(q, allowed: ["Detach", "Tty", "ConsoleSize"])
        try validateTypes(q, bools: ["Detach", "Tty"], arrays: ["ConsoleSize"])
        if q["Detach"].bool { throw unsupported("detached exec") }
        guard var session = execs[id] else { throw missing("exec", id) }
        guard q["Tty"].bool == session.request["Tty"].bool else {
            throw invalid("exec Tty must match its creation settings")
        }
        if q["ConsoleSize"] != .null {
            try validateConsoleSize(q["ConsoleSize"])
            let size = q["ConsoleSize"].array
            if q["Tty"].bool, size[0].int > 0, size[1].int > 0 {
                try await session.console.resize(height: UInt16(size[0].int), width: UInt16(size[1].int))
            }
        }
        if session.started { throw conflict("exec session has already started") }
        session.started = true
        execs[id] = session
        let current = session
        let keys = try parseDetachKeys(session.request["DetachKeys"].string)
        return Response(upgrade: { connection in
            try Task.checkCancellation()
            let (stream, continuation) = AsyncThrowingStream.makeStream(
                of: ExecFrame.self, bufferingPolicy: .bufferingOldest(64))
            await self.beginExec(current, continuation: continuation)
            try await connection.bridge(
                console: current.request["AttachStdin"].bool ? current.console : nil,
                detachKeys: current.request["Tty"].bool ? keys : [], closeStdin: true,
                closeOnDisconnect: !current.request["Tty"].bool
            ) { output in
                for try await frame in stream {
                    if current.request["Tty"].bool {
                        try await output.write(frame.data)
                    } else {
                        try await output.frame(frame.stream, frame.data)
                    }
                }
            }
        })
    }
    private func beginExec(_ current: ExecSession, continuation: AsyncThrowingStream<ExecFrame, any Error>.Continuation)
    {
        execs[current.id]?.running = true
        emit("container", "exec_start", current.containerID)
        let runtime = runtime
        execTasks[current.id] = Task {
            let code: Int32
            do {
                code = try await runtime.execute(
                    current.runtimeName, request: current.request, stdin: current.console.stdin,
                    started: { await current.console.connected($0) }
                ) { stream, data in
                    if case .dropped = continuation.yield(ExecFrame(stream: stream, data: data)) {
                        continuation.finish(throwing: APIError(503, "exec client did not consume output fast enough"))
                    }
                }
            } catch {
                code = 125
                continuation.yield(ExecFrame(stream: 2, data: Data("DockAir: \(error)\n".utf8)))
            }
            await current.console.finish()
            self.finishExec(current.id, code: code)
            continuation.finish()
            self.execTasks.removeValue(forKey: current.id)
        }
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
        execs[id]?.exitCode = code
        var labels = store.snapshot().containers[session.containerID]?.config["Labels"] ?? [:]
        labels["exitCode"] = .string(String(code))
        if let name = store.snapshot().containers[session.containerID]?.name { labels["name"] = .string(name) }
        emit("container", "exec_die", session.containerID, labels: labels)
    }

    func emit(_ kind: String, _ action: String, _ id: String, labels: JSON = [:]) {
        let now = Date().timeIntervalSince1970
        let event: JSON = [
            "Type": .string(kind), "Action": .string(action),
            "Actor": ["ID": .string(id), "Attributes": labels.isEmpty ? [:] : labels],
            "scope": "local", "time": .integer(Int64(now)), "timeNano": .integer(Int64(now * 1_000_000_000)),
            "status": .string(action), "id": .string(id),
        ]
        for (id, continuation) in subscribers {
            if case .dropped = continuation.yield(event) {
                continuation.finish()
                subscribers.removeValue(forKey: id)
            }
        }
    }
    func events(_ request: Request) throws -> Response {
        let filters = try request.filters(["type", "event", "container", "label"])
        if !request.value("since").isEmpty || !request.value("until").isEmpty {
            throw unsupported("historical or time-bounded events")
        }
        let id = newID()
        let (stream, continuation) = AsyncStream.makeStream(of: JSON.self, bufferingPolicy: .bufferingOldest(64))
        subscribers[id] = continuation
        continuation.onTermination = { _ in Task { await self.unsubscribe(id) } }
        return Response(contentType: "application/json") { output in
            for await event in stream {
                try Task.checkCancellation()
                guard matches(filters["type"], { $0 == event["Type"].string }),
                    matches(filters["event"], { $0 == event["Action"].string }),
                    matches(
                        filters["container"],
                        {
                            $0 == event["Actor"]["ID"].string || $0 == event["Actor"]["Attributes"]["name"].string
                                || event["Actor"]["ID"].string.hasPrefix($0)
                        }),
                    matchesLabels(event["Actor"]["Attributes"], filters["label"])
                else { continue }
                try await output.json(event)
            }
        }
    }
    private func unsubscribe(_ id: String) { subscribers.removeValue(forKey: id) }
}

private struct ExecFrame: Sendable {
    let stream: UInt8
    let data: Data
}

/// Scans backward with fixed-size buffers, even for a large log or a large tail count.
func seekTail(_ handle: FileHandle, lines: Int?) throws {
    guard let lines else {
        try handle.seek(toOffset: 0)
        return
    }
    let end = try handle.seekToEnd()
    if lines == 0 || end == 0 { return }
    var cursor = end
    var seen = 0
    var first = true
    while cursor > 0 {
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
