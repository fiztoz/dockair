import ContainerAPIClient
import Darwin
import Foundation

protocol IsolatedExecProcess: RuntimeProcess {
    func start() async throws
}

extension NativeProcess: IsolatedExecProcess {}

struct IsolatedExecRequest: Sendable {
    let command: [String]
    let stdin: FileHandle?
    let stdout: FileHandle
    let stderr: FileHandle

    static func apple(_ job: IsolatedPod, _ request: Self) async throws -> any IsolatedExecProcess {
        let client = ContainerClient()
        let snapshot = try await client.get(id: job.vm)
        let config = snapshot.configuration
        guard snapshot.id == job.vm, snapshot.status == .running, config.creationDate == job.created,
            config.labels[IsolatedPod.label] == job.owner
        else { throw conflict("isolated VM changed before exec") }
        var process = config.initProcess
        process.executable = request.command[0]
        process.arguments = Array(request.command.dropFirst())
        process.terminal = false
        let id = newID()
        try Task.checkCancellation()
        _ = try await client.createProcess(
            containerId: job.vm, processId: id, configuration: process,
            stdio: xpcTransferStdio([request.stdin, request.stdout, request.stderr]))
        // Apple Container uses the VM name for init. Only ever start or signal our distinct exec ID.
        return NativeProcess(containerID: job.vm, processID: id)
    }
}

extension Kubernetes {
    public func isolatedExec(
        _ name: String, pod: String, command: [String], stdin: FileHandle?, stdout: FileHandle, stderr: FileHandle
    ) async throws -> Int32 {
        guard command.first?.hasPrefix("/") == true, command.allSatisfy({ !$0.utf8.contains(0) }) else {
            throw invalid("expected an absolute guest executable and arguments without NUL bytes")
        }
        try prepare(readOnly: true)
        let original = try record(name)
        guard let job = original.isolated, job.name == pod else {
            throw conflict("expected an active isolated job for this Pod")
        }
        let request = IsolatedExecRequest(command: command, stdin: stdin, stdout: stdout, stderr: stderr)
        return try await runIsolatedExec(name, original, job, request)
    }

    func runIsolatedExec(_ name: String, _ original: Record, _ job: IsolatedPod, _ request: IsolatedExecRequest)
        async throws -> Int32
    {
        guard job.created != nil, job.exitCode == nil, let prepareExec = runtime.podVM?.prepareExec else {
            throw conflict("expected a running isolated VM")
        }
        try await checkExecTarget(name, original, job)
        let process = try await prepareExec(job, request)
        // Registration does not run the executable. Recheck after the name-based XPC lookup.
        try await checkExecTarget(name, original, job)
        do {
            try await process.start()
            return try await withThrowingTaskGroup(of: Int32.self) { group in
                group.addTask { try await process.wait() }
                group.addTask {
                    while true {
                        try await Task.sleep(for: .seconds(2))
                        try await checkExecTarget(name, original, job)
                    }
                }
                defer { group.cancelAll() }
                guard let code = try await group.next() else { throw CancellationError() }
                try Task.checkCancellation()
                return code
            }
        } catch {
            // A lost start reply is ambiguous. Never retry, signal init or take over job cleanup.
            await Task.detached { try? await process.kill() }.value
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    func checkExecTarget(_ name: String, _ original: Record, _ job: IsolatedPod) async throws {
        guard try await activeJob(name, original, job) else { throw conflict("isolated job is not running") }
        let current = try record(name)
        guard current.uuid == original.uuid, current.isolated?.nonce == job.nonce,
            current.isolated?.exitCode == nil
        else { throw conflict("isolated job ended before exec") }
        // A Running Pod can outlive its foreground runner. Probe the existing exclusive lease
        // without creating a lock file or preventing cleanup while exec runs.
        let fd = open(runnerLock(original), O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw conflict("missing isolated job lease") }
        defer { close(fd) }
        guard flock(fd, LOCK_SH | LOCK_NB) != 0, errno == EWOULDBLOCK else {
            throw conflict("isolated job has no active runner")
        }
        try Task.checkCancellation()
    }
}
