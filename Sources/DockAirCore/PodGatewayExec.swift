import Darwin
import Foundation

enum ExecContainer: Equatable, Sendable {
    case stock(id: String, runtimeName: String)
    case pod(id: String, project: String, generation: String, service: String)

    var id: String {
        switch self {
        case .stock(let id, _), .pod(let id, _, _, _): return id
        }
    }
}

extension Gateway {
    func execContainer(_ ref: String) async throws -> ExecContainer {
        if let member = try await podMember(ref) {
            guard member.state == "running" else { throw conflict("container is not running") }
            return .pod(id: member.id, project: member.project, generation: member.generation, service: member.service)
        }
        let (record, native) = try await lookup(ref)
        guard containerState(native) == "running" else { throw conflict("container is not running") }
        guard native?["configuration"]["labels"]["io.dockair.id"].string == record.id else {
            throw conflict("exec container ownership changed")
        }
        return .stock(id: record.id, runtimeName: record.runtimeName)
    }

    func executeSession(
        _ session: ExecSession, stdin: FileHandle?,
        started: @escaping @Sendable (any RuntimeProcess) async -> Void,
        output: @escaping @Sendable (UInt8, Data) async throws -> Void
    ) async throws -> Int32 {
        switch session.container {
        case .stock(_, let runtimeName):
            return try await runtime.execute(
                runtimeName, request: session.request, stdin: stdin, started: started, output: output)
        case .pod(_, let project, let generation, let service):
            let target = PodExecProcess(
                helper: try podHelperPath(), stateDirectory: store.directory + "/pods/" + project,
                generation: generation, service: service, execID: session.id)
            return try await target.execute(request: session.request, stdin: stdin, started: started, output: output)
        }
    }
}

/// Each helper connects to the exact supervisor generation selected at exec create.
/// Only ordinary stdio crosses its process boundary. Docker's framing stays in the gateway.
final class PodExecProcess: RuntimeProcess {
    private let child = Process()
    private let helper: String
    private let target: [String]
    private let execID: String
    private let expectedRunID: String?
    private let exit: Task<Int32, Never>
    private let terminated: AsyncStream<Int32>.Continuation

    init(
        helper: String, stateDirectory: String, generation: String, service: String, execID: String,
        expectedRunID: String? = nil
    ) {
        self.helper = helper
        self.target = ["--state-dir", stateDirectory, "--service", service, "--generation", generation]
        self.execID = execID
        self.expectedRunID = expectedRunID
        let (stream, terminated) = AsyncStream.makeStream(of: Int32.self, bufferingPolicy: .bufferingOldest(1))
        self.terminated = terminated
        self.exit = Task { await stream.first(where: { _ in true }) ?? 125 }
        child.terminationHandler = { process in
            terminated.yield(
                process.terminationReason == .exit ? process.terminationStatus : 128 + process.terminationStatus)
            terminated.finish()
        }
    }

    func wait() async throws -> Int32 { await exit.value }

    private func disconnect() {
        guard child.isRunning else { return }
        if expectedRunID == nil {
            _ = Darwin.kill(child.processIdentifier, SIGKILL)
        } else {
            _ = Darwin.kill(child.processIdentifier, SIGTERM)
            // Keep the helper alive to receive the supervisor's proof of probe exit.
            // A broken control channel must still release the gateway's local helper.
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [child] in
                if child.isRunning { _ = Darwin.kill(child.processIdentifier, SIGKILL) }
            }
        }
    }

    func kill() async throws { disconnect() }

    func resize(height: UInt16, width: UInt16) async throws {
        _ = try await ProcessRunner(binary: "python3").checked(
            ["-B", helper, "resize-exec"] + target + [
                "--exec-id", execID, "--rows", String(height), "--cols", String(width),
            ],
            timeout: .seconds(10))
    }

    func execute(
        request: JSON, stdin: FileHandle?, started: @escaping @Sendable (any RuntimeProcess) async -> Void,
        output: @escaping @Sendable (UInt8, Data) async throws -> Void
    ) async throws -> Int32 {
        defer { terminated.finish() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "dockair-pod-exec-" + UUID().uuidString)
        guard mkdir(directory.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { try? FileManager.default.removeItem(at: directory) }
        let ready = directory.appendingPathComponent("ready")
        let metadata = directory.appendingPathComponent("request.json")
        var settings: JSON = [
            "execID": .string(execID), "command": request["Cmd"], "environment": .strings(request["Env"].strings),
            "stdin": .bool(stdin != nil), "tty": .bool(request["Tty"].bool),
        ]
        if let expectedRunID { settings["expectedRunID"] = .string(expectedRunID) }
        if !request["User"].string.isEmpty { settings["user"] = request["User"] }
        if !request["WorkingDir"].string.isEmpty { settings["workingDir"] = request["WorkingDir"] }
        let size = request["ConsoleSize"].array
        if request["Tty"].bool, size.count == 2, size.allSatisfy({ $0.int > 0 }) {
            settings["rows"] = size[0]
            settings["cols"] = size[1]
        }
        guard
            FileManager.default.createFile(
                atPath: metadata.path, contents: try settings.data(), attributes: [.posixPermissions: 0o600])
        else { throw APIError(500, "cannot create private pod exec request") }

        child.executableURL = URL(fileURLWithPath: try executablePath("python3"))
        child.arguments =
            ["-B", helper, "stream-exec"] + target + ["--ready-file", ready.path, "--request-file", metadata.path]
        child.standardInput = stdin ?? FileHandle.nullDevice
        let stdout = Pipe()
        let stderr = Pipe()
        child.standardOutput = stdout
        child.standardError = stderr
        defer {
            for pipe in [stdout, stderr] {
                try? pipe.fileHandleForReading.close()
                try? pipe.fileHandleForWriting.close()
            }
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try child.run()
            do {
                try stdout.fileHandleForWriting.close()
                try stderr.fileHandleForWriting.close()
                try await awaitStart(ready, errors: stderr.fileHandleForReading)
                try? FileManager.default.removeItem(at: metadata)
                await started(self)
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for (pipe, stream, attach) in [
                        (stdout, UInt8(1), "AttachStdout"), (stderr, UInt8(2), "AttachStderr"),
                    ] {
                        group.addTask {
                            do {
                                try await pump(pipe.fileHandleForReading) { data in
                                    if request[attach].bool { try await output(stream, data) }
                                }
                            } catch {
                                self.disconnect()
                                throw error
                            }
                        }
                    }
                    try await group.waitForAll()
                }
                return try await wait()
            } catch {
                disconnect()
                _ = await exit.value
                throw error
            }
        } onCancel: {
            self.disconnect()
        }
    }

    private func awaitStart(_ ready: URL, errors: FileHandle) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while true {
            try Task.checkCancellation()
            // The helper atomically publishes this marker after starting the Linux
            // process. Checking it after observing termination covers instant exits.
            let running = child.isRunning
            if FileManager.default.fileExists(atPath: ready.path) { return }
            if !running {
                let bytes = try await readChunk(errors, count: 8192)
                let message = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw APIError(502, message.isEmpty ? "pod exec helper exited before starting the guest" : message)
            }
            guard ContinuousClock.now < deadline else {
                throw APIError(504, "pod exec did not start within 60 seconds")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
