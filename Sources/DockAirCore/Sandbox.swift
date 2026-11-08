import ContainerAPIClient
import Foundation

extension NativeRuntime {
    /// Runs only the selected file, with a read-only workspace and no network attachment.
    public func sandbox(
        file: String, image: String, memory: Int64, cpus: Int, timeout: Duration,
        output: @escaping @Sendable (UInt8, Data) async throws -> Void
    ) async throws -> Int32 {
        guard cpus > 0, memory > 0, timeout > .zero else {
            throw invalid("sandbox timeout, memory and CPUs must be positive")
        }
        try validateNativeResources(memory: memory, nanoCPUs: Int64(cpus) * 1_000_000_000)
        try checkReference(image)
        let source = try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
        defer { try? source.close() }
        let code = try source.read(upToCount: (1 << 20) + 1) ?? Data()
        guard code.count <= 1 << 20 else { throw invalid("sandbox script exceeds 1 MiB") }
        let name = "dockair-sandbox-" + newID().prefix(16)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(String(name)).path
        try privateDirectory(directory)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try code.write(to: URL(fileURLWithPath: directory + "/main.py"), options: .atomic)
        let config: JSON = [
            "Image": .string(image), "Cmd": ["python3", "/workspace/main.py"], "WorkingDir": "/workspace",
            "HostConfig": [
                "Memory": .integer(memory), "NanoCpus": .integer(Int64(cpus) * 1_000_000_000), "NetworkMode": "none",
            ],
        ]
        let record = ContainerRecord(
            id: newID(), name: String(name), runtimeName: String(name), created: nowString(), config: config,
            platform: "linux/arm64",
            mounts: [
                .init(type: "bind", name: "", source: directory, destination: "/workspace", rw: false, anonymous: false)
            ])
        let result: Result<Int32, any Error>
        do {
            result = .success(
                try await withTimeout(timeout) {
                    try await self.create(record, network: "none")
                    try Task.checkCancellation()
                    return try await self.runAttached(record.runtimeName, output: output)
                })
        } catch { result = .failure(error) }
        // Cleanup must survive cancellation of the caller and explicitly remove the microVM.
        let cleanup = await Task.detached {
            do {
                try await withTimeout(.seconds(30)) { try await self.delete(record.runtimeName, force: true) }
                return Optional<String>.none
            } catch {
                return runtimeError(error).status == 404 ? nil : String(describing: error)
            }
        }.value
        if let cleanup { throw APIError(500, "Sandbox \(name) needs cleanup: \(cleanup)") }
        return try result.get()
    }

    private func runAttached(_ name: String, output: @escaping @Sendable (UInt8, Data) async throws -> Void)
        async throws -> Int32
    {
        let client = ContainerClient()
        let stdout = Pipe()
        let stderr = Pipe()
        defer {
            try? stdout.fileHandleForReading.close()
            try? stderr.fileHandleForReading.close()
            try? stdout.fileHandleForWriting.close()
            try? stderr.fileHandleForWriting.close()
        }
        let process = try await client.bootstrap(
            id: name, stdio: xpcTransferStdio([nil, stdout.fileHandleForWriting, stderr.fileHandleForWriting]))
        try stdout.fileHandleForWriting.close()
        try stderr.fileHandleForWriting.close()
        let observed = NativeProcess(containerID: name, processID: process.id)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await observed.start()
            if Task.isCancelled {
                try? await signalNativeProcess(container: name, process: process.id)
                throw CancellationError()
            }
            return try await withThrowingTaskGroup(of: Int32?.self) { group in
                group.addTask {
                    try await pump(stdout.fileHandleForReading) { try await output(1, $0) }
                    return nil
                }
                group.addTask {
                    try await pump(stderr.fileHandleForReading) { try await output(2, $0) }
                    return nil
                }
                group.addTask { try await observed.wait() }
                var code: Int32 = -1
                do { for try await value in group { if let value { code = value } } } catch {
                    try? await signalNativeProcess(container: name, process: process.id)
                    group.cancelAll()
                    throw error
                }
                try Task.checkCancellation()
                return code
            }
        } onCancel: {
            Task { try? await signalNativeProcess(container: name, process: process.id) }
        }
    }
}
