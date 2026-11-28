import Containerization
import ContainerizationExtras
import Darwin
import Foundation
import vmnet

struct ProjectEndpoint: Encodable, Sendable {
    let name: String
    let address: String
    let gateway: String
    let prefixLength: Int
    let aliases: [String]
}

extension Configuration {
    func validateProject(networks: [String], work: String) throws -> [String] {
        try require(
            liveReplacement != true || deferMemberStart == true, "project replacement requires Engine lifecycle")
        try require((1...32).contains(members.count), "expected 1–32 project members")
        let networkNames = Set(networks)
        let normalizedNames = Set(networks.map { $0.lowercased() })
        let reserved: Set<String> = ["bridge", "default", "dockair-default", "host", "none"]
        try require(normalizedNames.isDisjoint(with: reserved), "reserved project network name")
        try require(
            !networks.isEmpty && normalizedNames.count == networks.count
                && networks.allSatisfy {
                    $0.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]{0,254}\z"#, options: .regularExpression) != nil
                }, "invalid or duplicate project network")
        let ownerNames = Set(owners)
        guard let projectInitfs, Set(projectInitfs.keys) == ownerNames, projectInitfs.values.contains(initfs),
            let projectDNSRoots, Set(projectDNSRoots.keys) == ownerNames, let projectDNSDirectory
        else { throw Failure("each project namespace needs its own init disk and DNS root") }
        let directory = try privateDirectory(projectDNSDirectory)
        let helper = directory + "/project-dns"
        try require(
            directory == work + "/project-dns"
                && (try ownedFile(helper)) == helper && FileManager.default.isExecutableFile(atPath: helper)
                && (try FileManager.default.contentsOfDirectory(atPath: directory)) == ["project-dns"],
            "invalid private DNS executable directory")
        for member in members {
            let owner = owner(of: member)
            try require(ownerNames.contains(owner), "member \(member.name) references an unknown namespace owner")
            let attachments = member.networkAttachments ?? []
            let ports = member.ports ?? []
            if owner != member.name {
                try require(
                    attachments.isEmpty && ports.isEmpty, "a shared-namespace member cannot own endpoints or ports")
                continue
            }
            try member.validateOwnerNetwork(names: networkNames)
        }
        return Array(projectInitfs.values) + Array(projectDNSRoots.values)
    }
}

extension Configuration.Member {
    func validateOwnerNetwork(names networkNames: Set<String>) throws {
        let owner = name
        let attachments = networkAttachments ?? []
        let ports = self.ports ?? []
        let names = Set(attachments.map(\.name))
        try require(
            (1...4).contains(attachments.count) && names.count == attachments.count
                && names.isSubset(of: networkNames), "invalid project network attachments for \(owner)")
        for endpoint in attachments {
            try require(
                endpoint.aliases.count <= 128
                    && endpoint.aliases.allSatisfy {
                        !$0.isEmpty && $0.utf8.count <= 253
                            && $0.split(separator: ".", omittingEmptySubsequences: false)
                                .allSatisfy { label in
                                    !label.isEmpty && label.utf8.count <= 63
                                        && label.utf8.allSatisfy {
                                            (65...90).contains($0) || (97...122).contains($0)
                                                || (48...57).contains($0)
                                                || $0 == 45 || $0 == 95
                                        }
                                }
                    }, "invalid DNS alias on \(endpoint.name)")
        }
        for port in ports {
            var address = in_addr()
            try require(
                port.protocol == "tcp" && (1...65535).contains(port.target)
                    && (0...65535).contains(port.published) && !port.hostIP.utf8.contains(0)
                    && inet_pton(AF_INET, port.hostIP, &address) == 1, "invalid IPv4 TCP port on \(owner)")
        }
    }
}

/// vmnet reserves a distinct subnet for the lifetime of each network reference.
/// Check its choice against the host's pre-existing routes as well (including VPN routes).
private func hostIPv4Routes() throws -> [CIDRv4] {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
    process.arguments = ["-rn", "-f", "inet"]
    process.environment = ["LC_ALL": "C"]
    let output = Pipe()
    process.standardOutput = output
    try process.run()
    let data = try output.fileHandleForReading.readToEnd() ?? Data()
    process.waitUntilExit()
    try require(process.terminationStatus == 0, "could not inspect IPv4 routes before creating project networks")
    let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
    guard let header = lines.firstIndex(where: { $0.hasPrefix("Destination") }) else {
        throw Failure("could not read IPv4 routing table")
    }
    return try lines.dropFirst(header + 1).compactMap { line in
        guard let destination = line.split(whereSeparator: \.isWhitespace).first, destination != "default" else {
            return nil
        }
        let fields = destination.split(separator: "/", omittingEmptySubsequences: false)
        let octets = fields[0].split(separator: ".", omittingEmptySubsequences: false)
        try require((1...4).contains(octets.count) && fields.count <= 2, "invalid host route \(destination)")
        let padded = octets.map(String.init) + Array(repeating: "0", count: 4 - octets.count)
        let prefix = fields.count == 2 ? String(fields[1]) : String(octets.count * 8)
        return try CIDRv4(padded.joined(separator: ".") + "/" + prefix)
    }
}

struct ProjectNetworks {
    private var networks: [String: VmnetNetwork] = [:]
    private(set) var interfaces: [String: [any Containerization.Interface]] = [:]
    private(set) var endpoints: [String: [ProjectEndpoint]] = [:]

    init(plan: Configuration, names: [String]) throws {
        let routes = try hostIPv4Routes()
        var conflicts: [VmnetNetwork] = []
        for name in names {
            while true {
                let network = try VmnetNetwork(mode: .VMNET_SHARED_MODE)
                let subnet = network.subnet
                if !routes.contains(where: {
                    $0.lower.value <= subnet.upper.value && subnet.lower.value <= $0.upper.value
                }) {
                    networks[name] = network
                    break
                }
                conflicts.append(network)
                try require(conflicts.count < 256, "vmnet could not reserve a subnet outside existing IPv4 routes")
            }
        }
        withExtendedLifetime(conflicts) {}

        for member in plan.members where plan.owner(of: member) == member.name {
            try attachOwner(member)
        }
    }

    mutating func attachOwner(_ member: Configuration.Member) throws {
        try require(
            (member.namespaceOwner ?? member.name) == member.name && endpoints[member.name] == nil,
            "expected a new namespace owner")
        try member.validateOwnerNetwork(names: Set(networks.keys))
        do {
            for (index, definition) in (member.networkAttachments ?? []).enumerated() {
                guard var network = networks[definition.name] else { throw Failure("unknown project network") }
                let interface =
                    try index == 0
                    ? network.createInterface(member.name)
                    : network.createInterfaceWithoutGateway(member.name)
                guard let interface else { throw Failure("vmnet did not provide an interface for \(member.name)") }
                networks[definition.name] = network
                interfaces[member.name, default: []].append(interface)
                endpoints[member.name, default: []].append(
                    .init(
                        name: definition.name, address: interface.ipv4Address.address.description,
                        gateway: network.ipv4Gateway.description,
                        prefixLength: Int(interface.ipv4Address.prefix.length),
                        aliases: definition.aliases))
            }
        } catch {
            do { try detachOwner(member.name) } catch let cleanup {
                throw Failure("\(error); interface rollback: \(cleanup)")
            }
            throw error
        }
    }

    mutating func detachOwner(_ owner: String) throws {
        // Release once the owner VM has stopped. Record each successful release
        // so the caller can retry if vmnet fails partway through the operation.
        while let attachment = endpoints[owner]?.last {
            try networks[attachment.name]?.releaseInterface(owner)
            endpoints[owner]?.removeLast()
            interfaces[owner]?.removeLast()
        }
        endpoints.removeValue(forKey: owner)
        interfaces.removeValue(forKey: owner)
    }

    func records(for owner: String, excluding removed: String? = nil) -> [String: [String]] {
        let visible = Set((endpoints[owner] ?? []).map(\.name))
        var records: [String: Set<String>] = [:]
        for (member, attachments) in endpoints where member != removed {
            for attachment in attachments {
                for alias in attachment.aliases + [member] {
                    let name = alias.lowercased()
                    if visible.contains(attachment.name) {
                        records[name, default: []].insert(attachment.address)
                    } else if records[name] == nil {
                        records[name] = []
                    }
                }
            }
        }
        return records.mapValues { $0.sorted() }
    }

    func dnsTables(excluding removed: String? = nil) -> [String: [String: [String]]] {
        var tables: [String: [String: [String]]] = [:]
        for owner in endpoints.keys where owner != removed {
            tables[owner] = records(for: owner, excluding: removed)
        }
        return tables
    }

    mutating func release() throws {
        for owner in Array(endpoints.keys) { try detachOwner(owner) }
        networks.removeAll()
    }
}
