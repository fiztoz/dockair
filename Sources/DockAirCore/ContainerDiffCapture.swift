import Foundation
import Synchronization

/// Bounded, cancellable transport to the inspector; it never invokes a shell or the target image.
func captureContainerDiff(
    _ runtime: any ContainerRuntime, helper: String, excluding: [String]
) async throws -> [JSON] {
    let output = Mutex((stdout: Data(), stderr: Data(), size: 0))
    let ignored = String(decoding: try JSON.strings(excluding).data(), as: UTF8.self)
    let request = JSON.object([
        "Cmd": .strings([
            "/usr/local/bin/python3", "-I", "-B", "-c", containerDiffScript,
            "/dockair-diff-base", "/dockair-diff-current", ignored,
        ]),
        "User": .string("0"), "WorkingDir": .string("/"),
        "AttachStdout": .bool(true), "AttachStderr": .bool(true), "Tty": .bool(false),
    ])
    let code = try await archiveExecute(
        runtime, helper, request: request, stdin: nil,
        output: { stream, bytes in
            try output.withLock { value in
                guard bytes.count <= containerDiffMaximumBytes - value.size else {
                    throw APIError(502, "filesystem diff inspector output exceeds 8 MiB")
                }
                value.size += bytes.count
                if stream == 1 {
                    value.stdout.append(bytes)
                } else if value.stderr.count < 16384 {
                    value.stderr.append(bytes.prefix(16384 - value.stderr.count))
                }
            }
        })
    try Task.checkCancellation()
    let captured = output.withLock { $0 }
    guard code == 0 else {
        let reason = String(decoding: captured.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let status = code == 60 ? 413 : code == 61 ? 501 : 502
        throw APIError(status, "filesystem diff inspector exited \(code): \(reason)")
    }
    let value: JSON
    do { value = try JSON.decode(captured.stdout) } catch { throw APIError(502, "invalid filesystem diff JSON") }
    guard case .array(let changes) = value else {
        throw APIError(502, "filesystem diff inspector did not return an array")
    }
    return try validatedContainerChanges(changes, excluding: excluding).array
}
