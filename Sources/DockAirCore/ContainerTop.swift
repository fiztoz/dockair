import Foundation
import Synchronization

extension Gateway {
    /// Apple has no host-side process-list API. Read the workload's PID namespace using its
    /// own ps, excluding the inspecting process. These are guest PIDs, never macOS PIDs.
    func containerTop(_ request: Request, ref: String) async throws -> Response {
        let arguments = try containerTopArguments(request)
        let (record, native) = try await lookup(ref)
        guard let native else { throw missing("native container", ref) }
        guard native["configuration"]["labels"]["io.dockair.id"].string == record.id else {
            throw conflict("top container ownership changed")
        }
        guard containerState(native) == "running" else { throw conflict("container is not running") }
        let runtime = runtime
        let captured = Mutex((stdout: Data(), stderr: Data(), size: 0))
        let code = try await withTimeout(.seconds(10)) {
            try await archiveExecute(
                runtime, record.runtimeName,
                request: [
                    "Cmd": .strings(["/bin/sh", "-c", containerTopScript, "dockair-top"] + arguments),
                    "User": "0", "WorkingDir": "/", "Tty": false,
                    "Env": ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C"],
                    "AttachStdout": true, "AttachStderr": true,
                ], stdin: nil
            ) { stream, chunk in
                try captured.withLock { value in
                    guard chunk.count <= 1_048_576 - value.size else {
                        throw APIError(502, "top output exceeds 1 MiB")
                    }
                    value.size += chunk.count
                    if stream == 1 {
                        value.stdout.append(chunk)
                    } else {
                        value.stderr.append(chunk.prefix(max(0, 16384 - value.stderr.count)))
                    }
                }
            }
        }
        try Task.checkCancellation()
        if code == 46 { throw unsupported("top requires /bin/sh and ps in the image") }
        guard code == 0 else {
            let message = captured.withLock { String(decoding: $0.stderr, as: UTF8.self) }
            throw APIError(500, "guest ps failed (\(code)): \(message)")
        }
        return try Response(json: parseContainerTop(captured.withLock { $0.stdout }))
    }
}

/// Like Moby, ps_args is whitespace-separated argument data, not a shell program. Header
/// remapping is deliberately unsupported: a renamed PPID column must never masquerade as PID.
func containerTopArguments(_ request: Request) throws -> [String] {
    for key in request.query.keys where key != "ps_args" { throw unsupported("top option \(key)") }
    if let values = request.query["ps_args"], values.count != 1 { throw invalid("ps_args accepts one value") }
    let value = request.value("ps_args")
    guard value.utf8.count <= 4096, !value.utf8.contains(0) else { throw invalid("invalid or oversized ps_args") }
    if value.contains("=") { throw unsupported("top ps_args header remapping and equals-form options") }
    let arguments = value.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    guard arguments.count <= 64 else { throw invalid("too many ps_args arguments") }
    return arguments.isEmpty ? ["-ef"] : arguments
}

/// Moby splits table fields on ASCII whitespace, preserving Unicode whitespace in command
/// arguments, and rejoins surplus fields into the final column (normally COMMAND/CMD).
private func topFields(_ text: Substring) -> [String] {
    text.split(whereSeparator: { " \t\n\r\u{0b}\u{0c}".contains($0) }).map(String.init)
}

func parseContainerTop(_ data: Data) throws -> JSON {
    let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
    guard let first = lines.first, first.hasPrefix("dockair-top:"),
        let ownPID = Int64(first.dropFirst("dockair-top:".count)), ownPID > 0
    else { throw APIError(502, "guest ps did not report the inspection PID") }
    let table = lines.dropFirst().filter { !topFields($0).isEmpty }
    guard let header = table.first else { throw APIError(502, "guest ps returned no header") }
    let titles = topFields(header)
    let pidColumns = titles.indices.filter { titles[$0] == "PID" }
    guard pidColumns.count == 1, let pidColumn = pidColumns.first else {
        throw unsupported("top requires exactly one unmodified PID column in guest ps output")
    }
    guard titles.count <= 64 else { throw unsupported("top supports at most 64 columns") }
    var rows: [JSON] = []
    for line in table.dropFirst() {
        let fields = topFields(line)
        guard fields.count >= titles.count, let pid = Int64(fields[pidColumn]), pid > 0 else {
            throw APIError(502, "guest ps returned a malformed process row")
        }
        if pid == ownPID { continue }
        guard rows.count < 10000 else { throw APIError(502, "top output exceeds 10000 process rows") }
        let row = Array(fields.prefix(titles.count - 1)) + [fields.dropFirst(titles.count - 1).joined(separator: " ")]
        rows.append(.strings(row))
    }
    return ["Titles": .strings(titles), "Processes": .array(rows)]
}

/// Only this fixed program is interpreted. User options are positional arguments, and exec
/// preserves $$ so the inspecting ps row can be removed even for custom column layouts.
let containerTopScript = #"""
    command -v ps >/dev/null 2>&1 || exit 46
    printf 'dockair-top:%s\n' "$$"
    exec ps "$@"
    """#
