import Foundation
import Synchronization

/// One post_start or pre_stop exec from Compose's normalized service model.
struct ComposeLifecycleHook: Sendable {
    let config: JSON

    init(_ hook: JSON, at location: String) throws {
        try composeFields(hook, ["command", "user", "working_dir", "environment", "privileged"], at: location)
        try validateTypes(
            hook, strings: ["user", "working_dir"], bools: ["privileged"], maps: ["environment"],
            stringArrays: ["command"])
        guard !hook["privileged"].bool else { throw unsupported("privileged Compose \(location) hooks") }
        let command = hook["command"].strings
        guard let first = command.first, !first.isEmpty, !command.contains(where: { $0.contains("\0") }) else {
            throw invalid("Compose \(location) requires a command")
        }
        let user = hook["user"].string
        guard !user.contains("\0") else { throw invalid("invalid Compose \(location) user") }
        let directory = hook["working_dir"].string
        let environment = try hook["environment"].object.map { key, value -> String in
            guard !key.isEmpty, !key.contains("="), !key.contains("\0") else {
                throw invalid("invalid Compose \(location) environment key")
            }
            if value == .null { return key }
            guard case .string(let text) = value else {
                throw invalid("invalid Compose \(location) environment value")
            }
            return key + "=" + text
        }.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        try validateEnvironment(environment, workingDirectory: directory)
        var config: JSON = ["Cmd": .strings(command)]
        if !user.isEmpty { config["User"] = .string(user) }
        if !directory.isEmpty { config["WorkingDir"] = .string(directory) }
        if !environment.isEmpty { config["Env"] = .strings(environment) }
        self.config = config
    }
}

extension ComposeOrchestrator {
    public func runPostStartHooks(service name: String, container: String) async throws {
        guard let service = project.services.first(where: { $0.name == name }) else {
            throw invalid("unknown Compose service \(name)")
        }
        try await runHooks(service.postStart, service: name, container: container)
    }

    func runHooks(_ hooks: [ComposeLifecycleHook], service: String, container: String) async throws {
        for hook in hooks {
            try Task.checkCancellation()
            var args = ["--host", "unix://" + socket, "exec"]
            let config = hook.config
            if let user = config["User"].optionalString { args += ["--user", user] }
            if let directory = config["WorkingDir"].optionalString { args += ["--workdir", directory] }
            var environment = ProcessInfo.processInfo.environment
            for entry in config["Env"].strings {
                // Compose sends a bare key to remove a variable. docker exec would otherwise
                // fill it from the CLI process environment, including secrets from the host.
                if !entry.contains("=") { environment.removeValue(forKey: entry) }
                args += ["--env", entry]
            }
            args += ["--", container] + config["Cmd"].strings
            let output = Mutex((stdout: HookOutputTail(), stderr: HookOutputTail()))
            let runner = ProcessRunner(binary: "docker", environment: environment)
            let code = try await runner.stream(args, timeout: nil) { stream, data in
                output.withLock { tails in
                    if stream == 1 { tails.stdout.append(data) } else { tails.stderr.append(data) }
                }
            }
            if code != 0 {
                let detail = output.withLock { tails in
                    let error = tails.stderr.text
                    return error.isEmpty ? tails.stdout.text : error
                }
                throw CommandError(
                    code: code,
                    description: "\(service) hook exited with status \(code)" + (detail.isEmpty ? "" : ": " + detail))
            }
        }
    }
}

/// Compose retains ten nonblank output lines per stream and caps the final diagnostic at 2048 bytes.
private struct HookOutputTail {
    private var lines: [String] = []
    private var partial = Data()

    mutating func append(_ data: Data) {
        var remaining = data[...]
        while let newline = remaining.firstIndex(of: 10) {
            partial.append(contentsOf: remaining[..<newline].prefix(2048 - partial.count))
            if let line = partialLine {
                lines.append(line)
                if lines.count > 10 { lines.removeFirst() }
            }
            partial.removeAll(keepingCapacity: true)
            remaining = remaining.suffix(from: remaining.index(after: newline))
        }
        partial.append(contentsOf: remaining.prefix(2048 - partial.count))
    }

    private var partialLine: String? {
        let line = String(decoding: partial, as: UTF8.self).split(separator: "\r").last
        guard let line, !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return String(line)
    }

    var text: String {
        var output = lines
        if let partialLine { output.append(partialLine) }
        let tail = output.suffix(10).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return String(decoding: tail.utf8.suffix(2048), as: UTF8.self)
    }
}
