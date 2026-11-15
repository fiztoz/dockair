import Darwin
import Foundation

/// Moby's `host-gateway` placeholder (v26.1.0 `opts/hosts.go`).
let hostGatewayName = "host-gateway"

/// Moby's default records (v26.1.0 `libnetwork/etchosts/etchosts.go` lines
/// 28-37). The guest kernel has IPv6, so the IPv6 records stay, as Moby keeps
/// them unless IPv6 is definitely disabled.
private let defaultHostsRecords = [
    ("127.0.0.1", "localhost"), ("::1", "localhost ip6-localhost ip6-loopback"), ("fe00::0", "ip6-localnet"),
    ("ff00::0", "ip6-mcastprefix"), ("ff02::1", "ip6-allnodes"), ("ff02::2", "ip6-allrouters"),
]

/// The longest self record: a 15-character IPv4, a 253-character FQDN and its
/// 63-character first label.
private let selfRecordBudget = "255.255.255.255\t".utf8.count + 253 + 1 + 63 + 1

/// Moby's `ValidateExtraHost` (v26.1.0 `opts/hosts.go` lines 180-193) cuts at
/// the first colon and accepts an IP address or `host-gateway`. Moby writes the
/// name verbatim; DockAir also refuses names that would change the file's
/// structure. `host-gateway` resolves to the primary network's gateway, which
/// is the Mac, so it needs a network.
func validateExtraHosts(_ entries: [String], networkMode: String) throws {
    guard entries.count <= 1024 else { throw invalid("at most 1024 extra hosts are supported") }
    for entry in entries {
        guard let (name, address) = splitExtraHost(entry), !name.isEmpty,
            name.utf8.allSatisfy({ (33...126).contains($0) && $0 != UInt8(ascii: "#") })
        else { throw invalid("bad format for add-host: \"\(entry)\"") }
        if address == hostGatewayName {
            if networkMode == "none" { throw invalid("host-gateway needs a container network, not network mode none") }
            continue
        }
        var v4 = in_addr()
        var v6 = in6_addr()
        guard inet_pton(AF_INET, address, &v4) == 1 || inet_pton(AF_INET6, address, &v6) == 1 else {
            throw invalid("invalid IP address in add-host: \"\(address)\"")
        }
    }
}

/// Moby's hosts file: the defaults, the extra hosts, then the self record
/// added when the endpoint joins, `FQDN` and its first label (`buildHostsFile`
/// and `updateHostsFile` in v26.1.0 `libnetwork/sandbox_dns_unix.go`), each as
/// `IP<TAB>names` (`etchosts.go` lines 21-24). Comment lines pad it to a
/// length that depends only on the extra hosts, so every rewrite of the
/// single-file share keeps its inode and size (see `writeResolverFile`).
/// `host-gateway` records are left out until the gateway is known.
func hostsContents(_ entries: [String], gateway: String?, selfAddress: String?, hostname: String) throws -> Data {
    var records = defaultHostsRecords
    for (name, address) in entries.compactMap(splitExtraHost) {
        if address == hostGatewayName {
            if let gateway { records.append((gateway, name)) }
        } else {
            records.append((address, name))
        }
    }
    if let selfAddress {
        let fqdn = hostname.hasSuffix(".") ? String(hostname.dropLast()) : hostname
        let label = fqdn.split(separator: ".", maxSplits: 1).first.map(String.init) ?? fqdn
        records.append((selfAddress, fqdn == label ? fqdn : fqdn + " " + label))
    }
    var text = records.map { "\($0.0)\t\($0.1)\n" }.joined()
    let length = hostsFileLength(entries)
    guard text.utf8.count <= length else { throw invalid("hosts file exceeds its reserved size") }
    var remaining = length - text.utf8.count
    while remaining > 0 {
        let width = min(64, remaining)
        text += String(repeating: "#", count: width - 1) + "\n"
        remaining -= width
    }
    return Data(text.utf8)
}

/// The defaults and extra hosts at their longest, plus the self record budget,
/// rounded up to 512 bytes.
func hostsFileLength(_ entries: [String]) -> Int {
    let defaults = defaultHostsRecords.reduce(0) { $0 + $1.0.utf8.count + $1.1.utf8.count + 2 }
    // A gateway is an IPv4 address of at most 15 characters.
    let extra = entries.compactMap(splitExtraHost).reduce(0) { total, record in
        total + record.name.utf8.count + (record.address == hostGatewayName ? 15 : record.address.utf8.count) + 2
    }
    let longest = defaults + extra + selfRecordBudget
    return (longest + 511) / 512 * 512
}

/// Splits a validated `NAME:ADDRESS` entry at its first colon, as Moby does.
private func splitExtraHost(_ entry: String) -> (name: String, address: String)? {
    guard let colon = entry.firstIndex(of: ":") else { return nil }
    return (String(entry[..<colon]), String(entry[entry.index(after: colon)...]))
}

extension Gateway {
    /// The per-container hosts file for a container with extra hosts.
    func hostsFilePath(_ record: ContainerRecord) throws -> String? {
        guard !record.config["HostConfig"]["ExtraHosts"].strings.isEmpty else { return nil }
        let directory = store.directory + "/hosts"
        try privateDirectory(directory)
        return directory + "/" + record.id
    }

    /// Writes the hosts file without the self record, before native creation
    /// and before every start, so a previous run's address never lingers.
    /// `host-gateway` comes from the primary network, which exists already.
    func writeHostsFile(_ path: String, record: ContainerRecord) async throws {
        let mode = record.config["HostConfig"]["NetworkMode"].string
        let network = mode.isEmpty || mode == "bridge" ? "default" : mode
        let gateway = try await runtime.networks().first { $0["id"].string == network }?["status"]["ipv4Gateway"]
            .optionalString
        try writeResolverFile(
            path,
            contents: hostsContents(
                record.config["HostConfig"]["ExtraHosts"].strings, gateway: gateway, selfAddress: nil, hostname: ""))
    }
}

/// Adds the self record once the process has started. Apple allocates the
/// address while booting and reports it only for a running container
/// (`RuntimeService.state`, `ContainersService.startProcess`), so there is no
/// earlier point at which it is known.
func writeStartedHostsFile(_ path: String, record: ContainerRecord, native: JSON) throws {
    let attachment = native["status"]["networks"].array.first
    let address = attachment?["ipv4Address"].string.split(separator: "/").first.map(String.init)
    try writeResolverFile(
        path,
        contents: hostsContents(
            record.config["HostConfig"]["ExtraHosts"].strings, gateway: attachment?["ipv4Gateway"].optionalString,
            selfAddress: address,
            hostname: record.config["Hostname"].optionalString ?? attachment?["hostname"].string ?? record.runtimeName))
}
