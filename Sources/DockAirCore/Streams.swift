import Foundation

struct ExecSession: Sendable {
    let id: String, containerID: String, runtimeName: String, request: JSON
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
                        try await output.frame(1, data)
                        continue
                    }
                    if !request.flag("follow") { break }
                    let native = try await runtime.container(record.runtimeName)
                    if containerState(native) != "running" {
                        // Drain bytes written between the first EOF and the state query.
                        let remaining = try await readChunk(handle)
                        if !remaining.isEmpty {
                            try await output.frame(1, remaining)
                            continue
                        }
                        break
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
            } catch {
                if !Task.isCancelled { try? await output.frame(2, Data("DockAir: \(error)\n".utf8)) }
            }
        }
    }

    func execCreate(_ request: Request, ref: String) async throws -> Response {
        let q = try request.json()
        try checkFields(
            q,
            allowed: [
                "Cmd", "Env", "User", "WorkingDir", "AttachStdin", "AttachStdout", "AttachStderr", "Tty", "Privileged",
            ])
        try validateTypes(
            q, strings: ["User", "WorkingDir"],
            bools: ["AttachStdin", "AttachStdout", "AttachStderr", "Tty", "Privileged"], stringArrays: ["Cmd", "Env"])
        guard let command = q["Cmd"].strings.first, !command.isEmpty else { throw invalid("exec requires a command") }
        if q["Tty"].bool || q["AttachStdin"].bool || q["Privileged"].bool {
            throw unsupported("interactive, TTY or privileged exec")
        }
        try validateEnvironment(q["Env"].strings, workingDirectory: q["WorkingDir"].string)
        let (record, native) = try await lookup(ref)
        guard containerState(native) == "running" else { throw conflict("container is not running") }
        if execs.count >= 1024 {
            execs = execs.filter { !$0.value.started || $0.value.running }
            guard execs.count < 1024 else { throw APIError(503, "too many pending exec sessions") }
        }
        let id = newID()
        execs[id] = ExecSession(id: id, containerID: record.id, runtimeName: record.runtimeName, request: q)
        return try Response(201, json: ["Id": .string(id)])
    }

    func execInspect(_ id: String) throws -> Response {
        guard let session = execs[id] else { throw missing("exec", id) }
        return try Response(json: [
            "ID": .string(id), "ContainerID": .string(session.containerID),
            "Running": .bool(session.running), "ExitCode": .integer(Int64(session.exitCode)), "Pid": 0,
            "OpenStdin": false, "OpenStdout": session.request["AttachStdout"],
            "OpenStderr": session.request["AttachStderr"],
            "ProcessConfig": [
                "entrypoint": session.request["Cmd"].array.first ?? "",
                "arguments": .array(Array(session.request["Cmd"].array.dropFirst())),
                "tty": false, "privileged": false, "user": session.request["User"],
            ],
        ])
    }

    func execStart(_ request: Request, id: String) throws -> Response {
        let q = try request.json()
        try checkFields(q, allowed: ["Detach", "Tty"])
        try validateTypes(q, bools: ["Detach", "Tty"])
        if q["Detach"].bool || q["Tty"].bool { throw unsupported("detached or TTY exec") }
        guard var session = execs[id] else { throw missing("exec", id) }
        if session.started { throw conflict("exec session has already started") }
        session.started = true
        session.running = true
        execs[id] = session
        let current = session
        let runtime = runtime
        emit("container", "exec_start", session.containerID)
        var response = Response(contentType: "application/vnd.docker.raw-stream", headers: ["Upgrade": "tcp"]) {
            output in
            let code: Int32
            do {
                code = try await runtime.execute(current.runtimeName, request: current.request) { stream, data in
                    try await output.frame(stream, data)
                }
            } catch {
                code = 125
                if !Task.isCancelled { try? await output.frame(2, Data("DockAir: \(error)\n".utf8)) }
            }
            await self.finishExec(id, code: code)
        }
        response.status = 101
        return response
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
