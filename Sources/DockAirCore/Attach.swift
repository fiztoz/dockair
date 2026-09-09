import Foundation

extension Gateway {
    func consoleForStart(_ record: ContainerRecord) async throws -> ConsoleSession {
        if let console = consoles[record.id], !(await console.finished), !(await console.started) { return console }
        if let previous = consoles[record.id] { await previous.finish() }
        let q = record.config
        let console = try ConsoleSession(
            openStdin: q["OpenStdin"].bool,
            size: q["Tty"].bool
                ? (q["ConsoleSize"] == .null ? q["HostConfig"]["ConsoleSize"] : q["ConsoleSize"]) : .null,
            persistentDirectory: q["Tty"].bool ? store.directory : nil)
        consoles[record.id] = console
        return console
    }

    func attach(_ request: Request, ref: String) async throws -> Response {
        let (record, native) = try await lookup(ref)
        guard let native else { throw missing("container", ref) }
        let tty = record.config["Tty"].bool
        let stream = request.flag("stream")
        let includeLogs = request.flag("logs")
        let wantsInput = stream && request.flag("stdin") && record.config["OpenStdin"].bool
        let wantsOutput = request.flag("stdout") || request.flag("stderr")
        if !tty, !request.flag("stdout"), request.flag("stderr") {
            throw unsupported("stderr-only attachment; Apple Container logs combine stdout and stderr")
        }
        let keys = try parseDetachKeys(request.value("detachKeys"))
        let running = containerState(native) == "running"
        let console: ConsoleSession?
        if !running, stream {
            console = try await consoleForStart(record)
        } else {
            console = consoles[record.id]
        }
        if wantsInput, running, !(await console?.acceptsInput ?? false) {
            throw unsupported("stdin is unavailable for this run; restart the container through DockAir")
        }
        // Establish the cursor before acknowledging attach so no post-handshake output is lost.
        let existingLog = running || !stream ? try await runtime.logs(record.runtimeName) : nil
        if let existingLog, !includeLogs { _ = try existingLog.seekToEnd() }
        let runtime = runtime
        let store = store
        var response = Response(upgrade: { connection in
            defer { try? existingLog?.close() }
            try await connection.bridge(
                console: wantsInput ? console : nil, detachKeys: tty && wantsInput ? keys : [],
                closeStdin: wantsInput && record.config["StdinOnce"].bool && !tty,
                closeOnDisconnect: wantsInput && record.config["StdinOnce"].bool && !tty
            ) { output in
                if !stream && !includeLogs { return }
                if let console, existingLog == nil {
                    while !(await console.started) {
                        try Task.checkCancellation()
                        if let failure = await console.failure { throw APIError(500, failure) }
                        // A very short run may already have exited before the reader resumes.
                        if await console.finished { break }
                        _ = try store.container(record.id)
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
                let log: FileHandle
                if let existingLog { log = existingLog } else { log = try await runtime.logs(record.runtimeName) }
                defer { if existingLog == nil { try? log.close() } }
                while true {
                    try Task.checkCancellation()
                    let data = try await readChunk(log)
                    if !data.isEmpty {
                        if wantsOutput {
                            if tty { try await output.write(data) } else { try await output.frame(1, data) }
                        }
                        continue
                    }
                    if !stream { return }
                    let stopped: Bool
                    if let console {
                        if let failure = await console.failure { throw APIError(500, failure) }
                        stopped = await console.finished
                    } else {
                        stopped = try await containerState(runtime.container(record.runtimeName)) != "running"
                    }
                    if stopped {
                        let remaining = try await readChunk(log)
                        if wantsOutput, !remaining.isEmpty {
                            if tty { try await output.write(remaining) } else { try await output.frame(1, remaining) }
                        }
                        return
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
        })
        response.headers["X-DockAir-Log-Streams"] = "combined"
        return response
    }

    func resizeContainer(_ request: Request, ref: String) async throws -> Response {
        let size = try terminalSize(request)
        let (record, native) = try await lookup(ref)
        guard record.config["Tty"].bool else { throw invalid("container does not have a TTY") }
        guard native != nil, let console = consoles[record.id] else {
            throw conflict("container terminal is unavailable; start it through this daemon")
        }
        try await console.resize(height: size.height, width: size.width)
        return Response(200)
    }
}
