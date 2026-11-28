import Darwin
import Foundation

struct PortBinding {
    let key: String
    let hostIP: String
    let hostPort: UInt16
    var proto: String { String(key.split(separator: "/")[1]) }
}

private func validateContainerPort(_ key: String) throws {
    let parts = key.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, let port = UInt16(parts[0]), port > 0,
        parts[0].allSatisfy({ $0.isASCII && $0.isNumber }), ["tcp", "udp"].contains(parts[1])
    else { throw invalid("port must be NUMBER/tcp or NUMBER/udp") }
}

/// Parse before allocating resources, including image-inherited exposed ports.
func requestedPortBindings(_ config: JSON) throws -> [PortBinding] {
    let host = config["HostConfig"]
    var ports = host["PortBindings"].object
    for key in config["ExposedPorts"].object.keys {
        try validateContainerPort(key)
        let values = ports[key] ?? .null
        if values != .null { guard case .array = values else { throw invalid("port bindings must be an array") } }
        if host["PublishAllPorts"].bool && values.array.isEmpty {
            ports[key] = [["HostPort": ""]]
        }
    }
    var result: [PortBinding] = []
    var explicit = Set<String>()
    for (key, values) in ports.sorted(by: { $0.key < $1.key }) {
        try validateContainerPort(key)
        if values != .null { guard case .array = values else { throw invalid("port bindings must be an array") } }
        for binding in values.array {
            guard case .object = binding else { throw invalid("port binding must be an object") }
            try checkFields(binding, allowed: ["HostIp", "HostPort"])
            try validateTypes(binding, strings: ["HostIp", "HostPort"])
            let value = binding["HostPort"].string
            if value.contains("-") && !value.hasPrefix("-") { throw unsupported("ranged host port allocation") }
            let port = value.isEmpty ? UInt16(0) : UInt16(value)
            guard let port, value.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                throw invalid("host port must be 0–65535 or empty for automatic allocation")
            }
            let ip = binding["HostIp"].optionalString ?? "0.0.0.0"
            var address = in_addr()
            guard !ip.contains("\0"), inet_pton(AF_INET, ip, &address) == 1 else {
                throw unsupported("non-IPv4 host port bindings")
            }
            let parsed = PortBinding(key: key, hostIP: ip, hostPort: port)
            // Apple's overlap check ignores host address, even for distinct interfaces.
            if port != 0 && !explicit.insert("\(port)/\(parsed.proto)").inserted {
                throw invalid("host ports for the same protocol may not overlap")
            }
            result.append(parsed)
            guard result.count <= 64 else { throw invalid("at most 64 published port bindings are supported") }
        }
    }
    return result
}

func publishedPorts(_ host: JSON) throws -> [String] {
    try requestedPortBindings(["HostConfig": host]).map { binding in
        guard binding.hostPort != 0 else { throw invalid("host port has not been allocated") }
        return "\(binding.hostIP):\(binding.hostPort):\(binding.key)"
    }
}

/// Reserve configured ports even while their native VM is stopped. Native
/// snapshots also cover workloads owned by other gateways and the Apple CLI.
func reservedHostPorts(snapshot: Snapshot, native: [JSON]) -> Set<String> {
    var result = Set<String>()
    for record in snapshot.containers.values where !record.hasOnlyInternalNetworks {
        for (key, values) in record.config["HostConfig"]["PortBindings"].object {
            guard let proto = key.split(separator: "/").last else { continue }
            for binding in values.array {
                if let port = UInt16(binding["HostPort"].string), port > 0 { result.insert("\(port)/\(proto)") }
            }
        }
    }
    for container in native {
        for binding in container["configuration"]["publishedPorts"].array {
            let port = binding["hostPort"].int
            let count = binding["count"] == .null ? 1 : binding["count"].int
            guard port > 0, count > 0, port + count <= 65536 else { continue }
            for offset in 0..<count { result.insert("\(port + offset)/\(binding["proto"].string)") }
        }
    }
    return result
}

/// Own socket probes until native creation and state persistence finish. Apple
/// binds its own sockets at start and offers no descriptor handoff; these are
/// temporary reservations, not a guarantee against later host-process races.
final class PortReservations {
    private var descriptors: [Int32] = []
    func release() {
        for descriptor in descriptors { close(descriptor) }
        descriptors.removeAll()
    }
    deinit { release() }

    func bindPort(_ port: UInt16, ip: String, proto: String) throws -> Bool {
        let descriptor = socket(AF_INET, proto == "tcp" ? SOCK_STREAM : SOCK_DGRAM, 0)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var retained = false
        defer { if !retained { close(descriptor) } }
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &address.sin_addr) == 1 else { throw invalid("invalid IPv4 binding address") }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 {
            if errno == EADDRINUSE { return false }
            throw APIError(
                500, "cannot reserve host port on \(ip): \(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))")
        }
        // Listening also prevents a SO_REUSEADDR listener taking a TCP probe's port.
        if proto == "tcp", listen(descriptor, 1) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        descriptors.append(descriptor)
        retained = true
        return true
    }
}

/// Apple Container binds published ports while it bootstraps the VM and reports a taken port
/// as a bare "Address already in use". After such a failure, find the fixed binding another
/// process holds, so the error names it the way Moby's does. Successful starts never probe.
func publishedPortConflict(_ error: any Error, config: JSON) -> APIError? {
    guard String(describing: error).contains("Address already in use"),
        let bindings = try? requestedPortBindings(config)
    else { return nil }
    for binding in bindings where binding.hostPort != 0 {
        let probe = PortReservations()
        defer { probe.release() }
        if (try? probe.bindPort(binding.hostPort, ip: binding.hostIP, proto: binding.proto)) == false {
            return APIError(
                500,
                "failed to bind host port \(binding.hostIP):\(binding.hostPort)/\(binding.proto): "
                    + "address already in use")
        }
    }
    return nil
}

/// A bounded search in the unprivileged dynamic range. The candidate override
/// allows deterministic occupied-port and exhaustion tests with real sockets.
func allocatePublishedPorts(
    _ config: inout JSON, bindings: [PortBinding], excluding reserved: Set<String>, candidates: [UInt16]? = nil
) throws -> PortReservations {
    let reservations = PortReservations()
    guard bindings.contains(where: { $0.hostPort == 0 }) else { return reservations }
    var used = reserved
    for binding in bindings where binding.hostPort != 0 { used.insert("\(binding.hostPort)/\(binding.proto)") }
    var resolved = config["HostConfig"]["PortBindings"].object
    for binding in bindings { resolved[binding.key] = [] }
    for binding in bindings {
        var port = binding.hostPort
        if port == 0 {
            // Stay below macOS's 49152–65535 ephemeral range: Apple binds at
            // start, and outgoing connections could take an allocated port first.
            let start = Int.random(in: 0..<16384)
            let choices = candidates ?? (0..<16384).map { UInt16(32768 + (start + $0) % 16384) }
            var attempts = 0
            for candidate in choices where candidate > 0 && !used.contains("\(candidate)/\(binding.proto)") {
                try Task.checkCancellation()
                attempts += 1
                if try reservations.bindPort(candidate, ip: binding.hostIP, proto: binding.proto) {
                    port = candidate
                    break
                }
                if attempts == 128 { break }
            }
            guard port != 0 else {
                throw APIError(503, "no available automatic \(binding.proto) host port; retry creation")
            }
            used.insert("\(port)/\(binding.proto)")
        }
        var values = resolved[binding.key]?.array ?? []
        values.append(["HostIp": .string(binding.hostIP), "HostPort": .string(String(port))])
        resolved[binding.key] = .array(values)
    }
    // Publish only a complete allocation. Throwing releases all probes and
    // leaves the input config unchanged, before any volumes or VM are created.
    config["HostConfig"]["PortBindings"] = .object(resolved)
    return reservations
}
