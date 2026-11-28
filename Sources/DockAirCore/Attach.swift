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
        let wantsStdout = request.flag("stdout")
        let wantsStderr = request.flag("stderr")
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
        let newCapture = !running && stream && !tty && logCollector != nil
        let existingLog: ContainerLogReader?
        if newCapture {
            // New journals are created at bootstrap. An existing one contains earlier starts.
            do { existingLog = try ContainerLogReader.journal(directory: store.directory, id: record.id) } catch let
                error as POSIXError where error.code == .ENOENT
            { existingLog = nil }
        } else {
            existingLog = running || !stream ? try await logReader(record, native: native) : nil
        }
        let separated = newCapture || existingLog?.separated == true
        if !tty, !separated, !wantsStdout, wantsStderr {
            throw unsupported("stderr-only attachment on a combined native log")
        }
        if let existingLog, !includeLogs { try existingLog.seek(lines: 0) }
        let runtime = runtime
        let store = store
        var response = Response(upgrade: { connection in
            defer { try? existingLog?.handle.close() }
            try await connection.bridge(
                console: wantsInput ? console : nil, detachKeys: tty && wantsInput ? keys : [],
                closeStdin: wantsInput && record.config["StdinOnce"].bool && !tty,
                closeOnDisconnect: wantsInput && record.config["StdinOnce"].bool && !tty
            ) { output in
                if !stream && !includeLogs { return }
                if let console, !running {
                    while !(await console.started) {
                        try Task.checkCancellation()
                        if let failure = await console.failure { throw APIError(500, failure) }
                        // A very short run may already have exited before the reader resumes.
                        if await console.finished { break }
                        _ = try store.container(record.id)
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
                let reader: ContainerLogReader
                if let existingLog {
                    reader = existingLog
                } else if newCapture {
                    reader = try ContainerLogReader.journal(directory: store.directory, id: record.id)
                } else {
                    reader = ContainerLogReader(handle: try await runtime.logs(record.runtimeName), separated: false)
                }
                defer { if existingLog == nil { try? reader.handle.close() } }
                try await reader.copy(
                    to: output, stdout: wantsStdout || (tty && wantsStderr), stderr: wantsStderr, tty: tty
                ) {
                    guard stream else { return false }
                    if let console {
                        if let failure = await console.failure { throw APIError(500, failure) }
                        if !(await console.finished) { return true }
                    } else {
                        do {
                            if try await containerState(runtime.container(record.runtimeName)) == "running" {
                                return true
                            }
                        } catch {
                            guard runtimeError(error).status == 404 else { throw error }
                        }
                    }
                    return try reader.writerActive()
                }
            }
        })
        response.headers["X-DockAir-Log-Streams"] = separated ? "separate" : "combined"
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
