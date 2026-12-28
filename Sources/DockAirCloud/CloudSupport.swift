import CloudHypervisor
import Foundation

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

// MARK: - Operations and exit codes

/// The single Cloud Hypervisor REST operation performed by one CLI invocation.
public enum CloudAction: String, Sendable, CaseIterable {
    case create
    case boot
    case status
    case pause
    case resume
    case shutdown

    /// Mutating operations may be sent to the VMM; a lost response is ambiguous.
    public var isMutation: Bool {
        self != .status
    }
}

public enum CloudExitCode: Int32, Sendable {
    /// The request was acknowledged by Cloud Hypervisor.
    case success = 0
    /// Definite failure: server rejection, unreadable response, or failed read.
    case failed = 1
    /// Refused before any request: bad socket, config, or arguments.
    case usage = 2
    /// A mutation was sent, but no response arrived. The outcome is unknown.
    case ambiguous = 3
}

// MARK: - Errors

public enum CloudError: Error, CustomStringConvertible, Sendable {
    /// The socket failed conservative local validation; nothing was sent.
    case unsafeSocket(String)
    /// The config could not be read, decoded, or verified lossless; nothing was sent.
    case invalidConfig(String)
    /// Cloud Hypervisor answered with a non-2xx HTTP status.
    case serverRejected(operation: CloudAction, status: Int, body: String)
    /// A 2xx response could not be decoded (or a status response could not be encoded).
    case invalidResponse(operation: CloudAction, detail: String, body: String)
    /// A read failed without a response; safe to retry because nothing was mutated.
    case transportFailure(operation: CloudAction, socketPath: String, detail: String)
    /// A mutation failed without a response. The VM may or may not have changed.
    case ambiguousOutcome(operation: CloudAction, socketPath: String, detail: String)

    public var exitCode: CloudExitCode {
        switch self {
        case .unsafeSocket, .invalidConfig:
            return .usage
        case .serverRejected, .invalidResponse, .transportFailure:
            return .failed
        case .ambiguousOutcome:
            return .ambiguous
        }
    }

    public var description: String {
        switch self {
        case .unsafeSocket(let reason):
            return "error: refusing socket: \(reason)"
        case .invalidConfig(let reason):
            return "error: invalid config: \(reason)"
        case .serverRejected(let operation, let status, let body):
            return
                "error: \(operation.rawValue) was rejected by Cloud Hypervisor (HTTP \(status)); body: \(body). No retry was attempted."
        case .invalidResponse(let operation, let detail, let body):
            return
                "error: \(operation.rawValue) received an unreadable response from Cloud Hypervisor: \(detail); body: \(body). No retry was attempted."
        case .transportFailure(let operation, let socketPath, let detail):
            return
                "error: \(operation.rawValue) failed without a response from Cloud Hypervisor at \(socketPath): \(detail). No retry was attempted."
        case .ambiguousOutcome(let operation, let socketPath, let detail):
            return
                "error: \(operation.rawValue) was sent to Cloud Hypervisor at \(socketPath), but the request did not complete: \(detail). The outcome is unknown: the VM may or may not have changed. dockair-cloud does not retry. Check the VM state with: dockair-cloud status --socket \(socketPath)"
        }
    }
}

// MARK: - Text and POSIX diagnostics

enum CloudText {
    /// Makes untrusted server bodies and error strings safe for a terminal and bounds their size.
    static func sanitize(_ raw: String, limit: Int = 512, emptyPlaceholder: String = "(empty)") -> String {
        var output = ""
        var count = 0
        var truncated = false
        for scalar in raw.unicodeScalars {
            let value = scalar.value
            if value == 0x09 || value == 0x0A || value == 0x0D {
                if count >= limit {
                    truncated = true
                    break
                }
                output.append(" ")
                count += 1
                continue
            }
            if value < 0x20 || value == 0x7F {
                continue
            }
            if count >= limit {
                truncated = true
                break
            }
            output.unicodeScalars.append(scalar)
            count += 1
        }
        output = output.trimmingCharacters(in: .whitespaces)
        if output.isEmpty {
            output = emptyPlaceholder
        }
        if truncated {
            output += "… (truncated)"
        }
        return output
    }

    static func sanitizeBody(_ data: Data, limit: Int = 300) -> String {
        let decoded = String(decoding: data.prefix(4096), as: UTF8.self)
        return sanitize(decoded, limit: limit, emptyPlaceholder: "(empty)")
    }
}

enum POSIXDiagnostics {
    static func message(_ code: Int32 = errno) -> String {
        guard let description = strerror(code) else {
            return "errno \(code)"
        }
        return String(cString: description)
    }
}

// MARK: - Socket validation

/// Conservative local checks performed before any request is attempted.
///
/// There is deliberately no default socket path: the caller must pass an
/// absolute path to a Unix socket that is owned by the current user, is a
/// socket (not a symlink or other file type), and is not accessible to group
/// or others.
public enum CloudSocketValidator {
    /// A conservative bound that fits inside `sun_path` on both Linux and macOS.
    public static let maximumPathBytes = 103

    public static func validate(path: String) throws {
        try validateSyntax(path)
        try validateFile(path)
    }

    static func validateSyntax(_ path: String) throws {
        guard !path.isEmpty else {
            throw CloudError.unsafeSocket("socket path is empty; pass --socket with an absolute path")
        }
        guard !path.utf8.contains(0) else {
            throw CloudError.unsafeSocket("socket path contains a NUL byte")
        }
        guard path.hasPrefix("/") else {
            throw CloudError.unsafeSocket("socket path must be absolute: \(CloudText.sanitize(path, limit: 200))")
        }
        guard !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw CloudError.unsafeSocket("socket path contains control characters")
        }
        let byteCount = path.utf8.count
        guard byteCount <= maximumPathBytes else {
            throw CloudError.unsafeSocket(
                "socket path is \(byteCount) bytes; a Unix socket path must be at most \(maximumPathBytes) bytes")
        }
        let components = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw CloudError.unsafeSocket(
                "socket path must be normalized: no empty, '.' or '..' components and no trailing slash")
        }
    }

    static func validateFile(_ path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw CloudError.unsafeSocket("socket path is not accessible: \(path) (\(POSIXDiagnostics.message(errno)))")
        }
        let mode = UInt32(info.st_mode)
        let fileType = mode & 0o170000
        if fileType == 0o120000 {
            throw CloudError.unsafeSocket("socket path must not be a symbolic link: \(path)")
        }
        guard fileType == 0o140000 else {
            throw CloudError.unsafeSocket("path is not a Unix socket: \(path)")
        }
        guard info.st_uid == geteuid() else {
            throw CloudError.unsafeSocket("socket is not owned by the current user: \(path)")
        }
        let permissions = mode & 0o777
        guard (permissions & 0o077) == 0, (permissions & 0o600) == 0o600 else {
            let rendered = "0" + String(permissions, radix: 8)
            throw CloudError.unsafeSocket(
                "socket permissions must be private to the owner (0600 or 0700, found \(rendered)): \(path)")
        }

        let parent = (path as NSString).deletingLastPathComponent
        var parentInfo = stat()
        guard stat(parent, &parentInfo) == 0 else {
            throw CloudError.unsafeSocket(
                "parent directory is not accessible: \(parent) (\(POSIXDiagnostics.message(errno)))")
        }
        let parentMode = UInt32(parentInfo.st_mode)
        guard (parentMode & 0o170000) == 0o040000 else {
            throw CloudError.unsafeSocket("parent path is not a directory: \(parent)")
        }
        let sticky = (parentMode & 0o1000) != 0
        let groupOrOtherWritable = (parentMode & 0o022) != 0
        guard !groupOrOtherWritable || sticky else {
            throw CloudError.unsafeSocket("parent directory is group- or world-writable and not sticky: \(parent)")
        }
        let parentOwner = parentInfo.st_uid
        guard parentOwner == 0 || parentOwner == geteuid() || sticky else {
            throw CloudError.unsafeSocket("parent directory is owned by another user: \(parent)")
        }
    }
}

// MARK: - Config loading

/// Loads an explicit Cloud Hypervisor `VmConfig` JSON document.
///
/// The document is decoded into the pinned `CloudHypervisor.VmConfig` and
/// re-encoded to verify that forwarding it through the typed client would not
/// drop or rewrite anything. Unknown fields are rejected instead of silently
/// discarded. Optional `null` values are treated as omitted.
public enum CloudConfigLoader {
    public static let maximumBytes = 1_048_576

    public static func load(from path: String) throws -> CloudHypervisor.VmConfig {
        guard !path.isEmpty else {
            throw CloudError.invalidConfig("config path is empty; pass --config with a JSON file")
        }
        guard !path.utf8.contains(0) else {
            throw CloudError.invalidConfig("config path contains a NUL byte")
        }
        var info = stat()
        guard lstat(path, &info) == 0 else {
            throw CloudError.invalidConfig(
                "config file is not accessible: \(path) (\(POSIXDiagnostics.message(errno)))")
        }
        let fileType = UInt32(info.st_mode) & 0o170000
        if fileType == 0o120000 {
            throw CloudError.invalidConfig("config file must not be a symbolic link: \(path)")
        }
        guard fileType == 0o100000 else {
            throw CloudError.invalidConfig("config path is not a regular file: \(path)")
        }
        guard info.st_size > 0 else {
            throw CloudError.invalidConfig("config file is empty: \(path)")
        }
        let size = UInt64(info.st_size)
        guard size <= UInt64(maximumBytes) else {
            throw CloudError.invalidConfig("config file is \(size) bytes; the limit is \(maximumBytes) bytes")
        }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw CloudError.invalidConfig(
                "cannot read config file \(path): \(CloudText.sanitize(error.localizedDescription, limit: 200))")
        }
        guard data.count <= maximumBytes else {
            throw CloudError.invalidConfig("config file grew beyond the \(maximumBytes) byte limit while reading")
        }
        let config: CloudHypervisor.VmConfig
        do {
            config = try JSONDecoder().decode(CloudHypervisor.VmConfig.self, from: data)
        } catch {
            throw CloudError.invalidConfig(
                "config file \(path) is not a valid Cloud Hypervisor VmConfig JSON document: \(CloudText.sanitize(error.localizedDescription, limit: 300))"
            )
        }
        try verifyRoundTrip(original: data, config: config, path: path)
        return config
    }

    static func verifyRoundTrip(original: Data, config: CloudHypervisor.VmConfig, path: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let encoded = try? encoder.encode(config) else {
            throw CloudError.invalidConfig("config file \(path) could not be re-encoded for verification")
        }
        guard let originalObject = try? JSONSerialization.jsonObject(with: original, options: []),
            let encodedObject = try? JSONSerialization.jsonObject(with: encoded, options: [])
        else {
            throw CloudError.invalidConfig("config file \(path) must contain a single JSON object")
        }
        // Use canonical JSON on both platforms. AnyObject.isEqual needs Objective-C interop,
        // and NSNumber equality can conflate a boolean with an integer.
        func canonical(_ object: Any) throws -> Data {
            try JSONSerialization.data(withJSONObject: normalizeNulls(object), options: [.sortedKeys])
        }
        guard try canonical(originalObject) == canonical(encodedObject) else {
            throw CloudError.invalidConfig(
                "config file \(path) contains fields this dockair-cloud build does not model (or values that would change when forwarded); refusing to rewrite the configuration. Supported top-level fields are cpus, memory, payload, disks, net, fs, vsock, console and serial."
            )
        }
    }

    static func normalizeNulls(_ value: Any) -> Any {
        if let dictionary = value as? [String: Any] {
            var result: [String: Any] = [:]
            for (key, item) in dictionary {
                if item is NSNull {
                    continue
                }
                result[key] = normalizeNulls(item)
            }
            return result
        }
        if let array = value as? [Any] {
            return array.map(normalizeNulls)
        }
        return value
    }
}

// MARK: - Session

/// Performs exactly one Cloud Hypervisor REST operation over an explicit socket.
///
/// No retries are attempted anywhere in this type. A transport failure while
/// sending a mutation is reported as ``CloudError/ambiguousOutcome(operation:socketPath:detail:)``
/// because the VMM may have acted on the request before the connection failed.
public struct CloudSession: Sendable {
    public let socketPath: String

    public init(socketPath: String) {
        self.socketPath = socketPath
    }

    /// Returns the text to print on stdout for `action`.
    public func perform(_ action: CloudAction, configPath: String? = nil) async throws -> String {
        try CloudSocketValidator.validate(path: socketPath)

        let config: CloudHypervisor.VmConfig?
        switch action {
        case .create:
            guard let configPath else {
                throw CloudError.invalidConfig("create requires an explicit --config JSON file")
            }
            config = try CloudConfigLoader.load(from: configPath)
        default:
            if configPath != nil {
                throw CloudError.invalidConfig("--config is only valid with create")
            }
            config = nil
        }

        let client: CloudHypervisor.Client
        do {
            client = try CloudHypervisor.Client(
                socketPath: URL(fileURLWithPath: socketPath, isDirectory: false)
            )
        } catch {
            let detail = CloudText.sanitize(String(describing: error), limit: 200)
            throw CloudError.unsafeSocket("Cloud Hypervisor client rejected the socket path: \(detail)")
        }

        do {
            let output = try await execute(action, config: config, client: client)
            try? await client.shutdown()
            return output
        } catch {
            try? await client.shutdown()
            throw Self.map(error, action: action, socketPath: socketPath)
        }
    }

    private func execute(
        _ action: CloudAction,
        config: CloudHypervisor.VmConfig?,
        client: CloudHypervisor.Client
    ) async throws -> String {
        switch action {
        case .create:
            guard let config else {
                throw CloudError.invalidConfig("create requires an explicit --config JSON file")
            }
            try await client.vmCreate(config)
            return "create: ok"
        case .boot:
            try await client.vmBoot()
            return "boot: ok"
        case .pause:
            try await client.vmPause()
            return "pause: ok"
        case .resume:
            try await client.vmResume()
            return "resume: ok"
        case .shutdown:
            try await client.vmShutdown()
            return "shutdown: ok"
        case .status:
            let info = try await client.vmInfo()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data: Data
            do {
                data = try encoder.encode(info)
            } catch {
                let detail = CloudText.sanitize(String(describing: error), limit: 200)
                throw CloudError.invalidResponse(
                    operation: .status, detail: "could not encode vm.info response: \(detail)", body: "(empty)")
            }
            guard let text = String(data: data, encoding: .utf8) else {
                throw CloudError.invalidResponse(
                    operation: .status, detail: "vm.info response was not valid UTF-8", body: "(empty)")
            }
            return text
        }
    }

    static func map(_ error: Error, action: CloudAction, socketPath: String) -> CloudError {
        if let cloudError = error as? CloudError {
            return cloudError
        }
        if let hypervisorError = error as? CloudHypervisor.Error {
            switch hypervisorError {
            case .transport(let underlying):
                let detail = CloudText.sanitize(String(describing: underlying), limit: 300)
                if action.isMutation {
                    return .ambiguousOutcome(operation: action, socketPath: socketPath, detail: detail)
                }
                return .transportFailure(operation: action, socketPath: socketPath, detail: detail)
            case .http(let status, let body):
                return .serverRejected(
                    operation: action,
                    status: Int(status.code),
                    body: CloudText.sanitizeBody(body)
                )
            case .decoding(let underlying, let body):
                let detail = CloudText.sanitize(String(describing: underlying), limit: 300)
                return .invalidResponse(operation: action, detail: detail, body: CloudText.sanitizeBody(body))
            case .invalidSocketPath(let path):
                return .unsafeSocket(
                    "Cloud Hypervisor rejected the socket path: \(CloudText.sanitize(path, limit: 200))")
            }
        }
        let detail = CloudText.sanitize(String(describing: error), limit: 300)
        if action.isMutation {
            return .ambiguousOutcome(operation: action, socketPath: socketPath, detail: detail)
        }
        return .transportFailure(operation: action, socketPath: socketPath, detail: detail)
    }
}
