import Darwin
import Foundation

/// Local Compose configs and secrets are read-only binds of the granted files.
/// Only paths and filesystem metadata enter the Compose model or config hash.
struct ComposeFileGrant: Sendable {
    let source: String
    let target: String
    let mode: UInt16?

    var mount: JSON {
        [
            "type": "bind", "source": .string(source), "target": .string(target), "read_only": true,
            "bind": ["create_host_path": false],
        ]
    }

    func fileIdentity() throws -> String {
        var info = stat()
        guard stat(source, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw invalid("Compose file grant at \(source) must be an existing regular file")
        }
        // Stock VirtioFS can report 0600 inside the guest yet permit other guest UIDs
        // to read the file. A private source needs an explicit service-wide grant.
        guard (mode ?? info.st_mode) & 0o444 == 0o444 else {
            throw unsupported(
                "per-user read permissions on a Compose file grant at \(target). "
                    + "Keep the host file private and set mode: 0444 only to grant read access to every process in this service"
            )
        }
        guard info.st_mode & 0o444 != 0, access(source, R_OK) == 0 else {
            throw invalid("Compose file grant at \(source) must be readable by DockAir")
        }
        // The bind itself removes writes. Execution must apply uniformly, and the
        // host file must already have the requested execute bits.
        let hostExecute = info.st_mode & 0o111
        let requestedExecute = (mode ?? info.st_mode) & 0o111
        guard hostExecute == requestedExecute, hostExecute == 0 || hostExecute == 0o111 else {
            throw unsupported("per-user or remapped execute permissions on a Compose file grant at \(target)")
        }
        return "\(info.st_dev):\(info.st_ino)"
    }
}

struct ComposeFileResources {
    let secrets: [String: String]
    let configs: [String: String]

    init(_ project: JSON) throws {
        func files(_ kind: String) throws -> [String: String] {
            try project[kind].object.mapValues { definition in
                try composeFields(definition, ["name", "file", "external"], at: kind)
                try validateTypes(definition, strings: ["name", "file"], bools: ["external"])
                guard !definition["external"].bool else { throw unsupported("external Compose \(kind)") }
                let path = definition["file"].string
                guard path.hasPrefix("/"), !path.contains("\0") else {
                    throw invalid("Compose \(kind) requires a normalized absolute file path")
                }
                return path
            }
        }
        secrets = try files("secrets")
        configs = try files("configs")
    }

    func grants(for service: JSON) throws -> [ComposeFileGrant] {
        func resolve(_ kind: String, files: [String: String], base: String) throws -> [ComposeFileGrant] {
            try service[kind].array.map { grant in
                try composeFields(grant, ["source", "target", "mode", "uid", "gid"], at: kind + " grant")
                try validateTypes(grant, strings: ["source", "target", "uid", "gid", "mode"])
                let key = grant["source"].string
                guard let source = files[key] else { throw invalid("undefined Compose \(kind) grant \(key)") }
                guard grant["uid"] == .null, grant["gid"] == .null else {
                    throw unsupported("uid or gid remapping for local Compose \(kind) files")
                }
                let requested = grant["target"].string
                let target = requested.hasPrefix("/") ? requested : base + (requested.isEmpty ? key : requested)
                let mode = UInt16(grant["mode"].string, radix: 8)
                if grant["mode"] != .null {
                    guard let mode, mode <= 0o777 else { throw invalid("invalid Compose file mode for \(target)") }
                }
                return ComposeFileGrant(source: source, target: target, mode: mode)
            }
        }
        return try resolve("secrets", files: secrets, base: "/run/secrets/")
            + resolve("configs", files: configs, base: "/")
    }
}

extension ComposeProject {
    public var hasLocalFileModes: Bool { services.contains { $0.fileGrants.contains { $0.mode != nil } } }
}
