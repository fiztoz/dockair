import Darwin
import Foundation

let serviceDNSImage = "coredns/coredns:1.14.7"
let serviceDNSReadyName = "dockair-dns-ready.invalid"

extension ContainerRuntime {
    public func checkDNSResolver(_ address: String) async throws -> Bool { try await serviceDNSReady(address) }
}

extension Gateway {
    /// Called under the mutation gate before native creation or bootstrap.
    func prepareServiceDNS(_ record: ContainerRecord, network: JSON) async throws -> String {
        let id = network["ID"].string
        if containerNetworkNames(record).contains("default") { try await prepareMixedDefaultBridge() }
        let nativeNetworks = try await runtime.networks()
        let verified = ownedDiscoveryNetworks(store.snapshot(), nativeNetworks)
        let resolver = serviceDNSResolverNetwork(record, primary: network, verified: verified)
        let address = try await ensureServiceDNS(resolver, nativeNetworks: nativeNetworks).address
        // A secondary-only bridge can disappear as soon as this workload exits.
        // Keep all managed networks attached. The original bind path stays stable across starts and upgrades.
        if containerNetworkNames(record).count > 1 {
            try await ensureManagedNetworkAnchors(record, excluding: resolver["ID"].string)
        }
        let path = try serviceDNSDirectory(id) + "/" + record.id + ".resolv"
        try writeResolverFile(path, contents: resolverContents(address, config: record.config))
        return path
    }

    /// Containers created before resolver-file injection still need their managed bridges pinned on start.
    func ensureManagedNetworkAnchors(_ record: ContainerRecord, excluding primary: String? = nil) async throws {
        let memberships = containerNetworkNames(record)
        let managed = store.snapshot().networks.values.filter {
            $0["ID"].string != primary
                && (memberships.contains($0["Name"].string) || memberships.contains($0["ID"].string))
        }
        for network in managed.sorted(by: { $0["Name"].string < $1["Name"].string }) {
            _ = try await ensureServiceDNS(network)
        }
    }

    func refreshServiceDNS() async {
        let snapshot = store.snapshot()
        // An older gateway may already have workloads using secondary networks without helpers.
        let memberships = Set(snapshot.containers.values.flatMap(containerNetworkNames))
        let networks = snapshot.networks.values.filter {
            $0["ServiceDNS"].bool || ($0["ServiceDNS"] == .null && memberships.contains($0["Name"].string))
        }
        guard !networks.isEmpty else { return }
        let nativeNetworks = try? await runtime.networks()
        let verified = ownedDiscoveryNetworks(snapshot, nativeNetworks ?? [])
        for network in networks {
            let id = network["ID"].string
            if let retry = dnsRetryAfter[id], retry > Date() { continue }
            do {
                let address = try await ensureServiceDNS(network, nativeNetworks: nativeNetworks).address
                for record in snapshot.containers.values where record.serviceDNSPath != nil {
                    guard let primary = primaryServiceDNSNetwork(record, networks: snapshot.networks),
                        serviceDNSResolverNetwork(record, primary: primary, verified: verified)["ID"].string == id,
                        verified[id] != nil
                    else { continue }
                    let expected = try serviceDNSDirectory(primary["ID"].string) + "/" + record.id + ".resolv"
                    guard record.serviceDNSPath == expected else { throw invalid("unexpected service DNS file path") }
                    try writeResolverFile(expected, contents: resolverContents(address, config: record.config))
                }
                dnsRetryAfter.removeValue(forKey: id)
                dnsErrors.removeValue(forKey: id)
            } catch {
                let message = String(describing: error)
                if dnsErrors[id] != message {
                    FileHandle.standardError.write(
                        Data("DockAir: service DNS for \(network["Name"].string): \(message)\n".utf8))
                }
                dnsErrors[id] = message
                dnsRetryAfter[id] = Date().addingTimeInterval(5)
            }
        }
    }

    /// Returns the helper's address, and whether this call rewrote its Corefile.
    private func ensureServiceDNS(_ network: JSON, nativeNetworks cached: [JSON]? = nil) async throws
        -> (address: String, changed: Bool)
    {
        let id = network["ID"].string
        let name = network["Name"].string
        let nativeNetworks: [JSON]
        if let cached { nativeNetworks = cached } else { nativeNetworks = try await runtime.networks() }
        guard let nativeNetwork = nativeNetworks.first(where: { $0["id"].string == name }),
            nativeNetwork["configuration"]["labels"]["io.dockair.id"].string == id
        else { throw conflict("service DNS network is missing or its ownership changed: \(name)") }
        let nativeContainers = try await runtime.containers()
        let helperName = serviceDNSName(id)
        var native = nativeContainers.first { $0["id"].string == helperName }
        if let native {
            guard native["configuration"]["labels"]["io.dockair.id"].string == id,
                native["configuration"]["labels"]["io.dockair.service-dns"].string == id
            else { throw conflict("service DNS helper name belongs to another resource: \(helperName)") }
        }
        let starting = native == nil || containerState(native) != "running"
        if bridgePolicy != .native && starting && !network["BridgeUnused"].bool {
            // The empty network may remember a bridge now used by another network.
            // The missing key in older stores also means its history is unknown.
            guard canReattachNetwork(name, containers: nativeContainers) else {
                throw conflict(
                    "service DNS for \(name) deferred: its network is empty and another network has running guests; "
                        + "recreate the empty network or stop the other guests before retrying")
            }
        }
        if !network["ServiceDNS"].bool {
            try store.update { $0.networks[id]?["ServiceDNS"] = true }
        }
        let directory = try serviceDNSDirectory(id)
        let discovery = ServiceDiscovery(
            snapshot: store.snapshot(), containers: nativeContainers, nativeNetworks: nativeNetworks)
        let contents = Data(serviceDNSCorefile(discovery, networkID: id).utf8)
        let corefile = directory + "/Corefile"
        let changed = (try? Data(contentsOf: URL(fileURLWithPath: corefile))) != contents
        if changed { try contents.write(to: URL(fileURLWithPath: corefile), options: .atomic) }
        if native == nil { try await runtime.create(serviceDNSRecord(network, directory: directory), network: name) }
        if starting {
            if network["BridgeUnused"].bool {
                // Creating the helper does not attach the interface. Persist history just before
                // the first start so a failed image pull can retry safely, and a crash cannot erase it.
                try store.update { $0.networks[id]?["BridgeUnused"] = false }
            }
            _ = try await runtime.start(helperName)
            native = try await runtime.container(helperName)
        }
        guard let attachment = native?["status"]["networks"].array.first(where: { $0["network"].string == name }),
            let address = discoveryIPv4(attachment["ipv4Address"].string)
        else { throw APIError(502, "service DNS helper has no usable network address") }
        var unreachable: POSIXError?
        for _ in 0..<(starting ? 20 : 1) {
            try Task.checkCancellation()
            do {
                if try await runtime.checkDNSResolver(address) { return (address, changed) }
                unreachable = nil
            } catch let error as POSIXError {
                unreachable = error
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let unreachable else {
            throw APIError(502, "service DNS helper did not become ready: \(helperName)")
        }
        throw APIError(
            502,
            "service DNS helper did not become ready: \(helperName): the host cannot send to \(address): "
                + "\(String(cString: strerror(unreachable.code.rawValue))); "
                + "a VPN or firewall may be blocking traffic to container networks")
    }

    /// Docker's embedded DNS answers for a container once its start returns. The reconciliation
    /// loop and CoreDNS's reload interval would publish it seconds later, so a dependent service
    /// such as an nginx proxy could start first and fail to resolve it. Publish right away and wait,
    /// bounded, until each helper answers the container's name with its address.
    func publishServiceDNSRecords(_ record: ContainerRecord, timeout: Duration = .seconds(5)) async {
        let names = containerNetworkNames(record)
        let networks = store.snapshot().networks.values.filter { network in
            network["ServiceDNS"].bool
                && (names.contains(network["ID"].string) || names.contains(network["Name"].string))
        }
        guard let name = discoveryName(record.name), !networks.isEmpty else { return }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        for network in networks.sorted(by: { $0["Name"].string < $1["Name"].string }) {
            do {
                while ContinuousClock.now < deadline {
                    // Apple may report the new attachment only after the process starts, so regenerate
                    // until the record is in; CoreDNS picks it up at its next reload check. SIGUSR1 is
                    // not used: it races that check and the Corefile's atomic replacement.
                    let helper = try await ensureServiceDNS(network).address
                    let native = try await runtime.container(record.runtimeName)
                    guard containerState(native) == "running",
                        let attachment = native["status"]["networks"].array.first(where: {
                            $0["network"].string == network["Name"].string
                        }),
                        let address = discoveryIPv4(attachment["ipv4Address"].string)
                    else { break }
                    if try await serviceDNSAnswers(helper, name: name, address: address) { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
            } catch {
                FileHandle.standardError.write(
                    Data("DockAir: service DNS record for \(record.name) on \(network["Name"].string): \(error)\n".utf8)
                )
            }
        }
    }

    func removeServiceDNS(_ network: JSON) async throws {
        guard network["ServiceDNS"].bool else { return }
        let id = network["ID"].string
        let name = serviceDNSName(id)
        do {
            let native = try await runtime.container(name)
            guard native["configuration"]["labels"]["io.dockair.id"].string == id,
                native["configuration"]["labels"]["io.dockair.service-dns"].string == id
            else { throw conflict("refusing to delete an unowned service DNS helper") }
            try await runtime.delete(name, force: true)
        } catch {
            if runtimeError(error).status != 404 { throw error }
        }
        dnsRetryAfter.removeValue(forKey: id)
        dnsErrors.removeValue(forKey: id)
    }

    func serviceDNSDirectory(_ id: String) throws -> String {
        guard id.count == 64, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw invalid("invalid service DNS network ID")
        }
        let root = store.directory + "/dns"
        try privateDirectory(root)
        let directory = root + "/" + id
        try privateDirectory(directory)
        return directory
    }
}

func serviceDNSName(_ id: String) -> String { "dockair-dns-" + id.prefix(24) }

func serviceDNSResolverNetwork(_ record: ContainerRecord, primary: JSON, verified: [String: JSON]) -> JSON {
    guard verified[primary["ID"].string]?["Internal"].bool == true else { return primary }
    let names = containerNetworkNames(record)
    // Each resolver runs on one network. An internal-only helper cannot query upstream on behalf of a dual-homed guest.
    // The built-in bridge has no managed helper; retain private service discovery if no routed helper is available.
    return verified.values.filter {
        !$0["Internal"].bool && (names.contains($0["Name"].string) || names.contains($0["ID"].string))
    }.min { $0["Name"].string < $1["Name"].string } ?? primary
}

func serviceDNSRecord(_ network: JSON, directory: String) -> ContainerRecord {
    let id = network["ID"].string
    let name = serviceDNSName(id)
    return ContainerRecord(
        id: id, name: name, runtimeName: name, created: network["Created"].string,
        config: [
            "Image": .string(serviceDNSImage), "Entrypoint": ["/coredns"], "Cmd": ["-conf", "/config/Corefile"],
            "User": "0", "Labels": ["io.dockair.service-dns": .string(id)],
            "HostConfig": ["Memory": 268_435_456, "NanoCpus": 1_000_000_000, "ReadonlyRootfs": true],
        ], platform: "linux/arm64",
        mounts: [
            ResolvedMount(
                type: "bind", name: "", source: directory, destination: "/config", rw: false, anonymous: false)
        ])
}

func serviceDNSCorefile(_ discovery: ServiceDiscovery, networkID: String) -> String {
    let clients = discovery.networks[networkID]?.clientNetworks ?? [:]
    let linked = discovery.networks[networkID]?.clientLinks ?? [:]
    let groups = Dictionary(grouping: clients.filter { $0.value.count > 1 || linked[$0.key] != nil }) { client in
        linked[client.key] == nil ? client.value.joined(separator: ",") : "links:" + client.key
    }
    var blocks: [String] = []
    for (index, group) in groups.sorted(by: { $0.key < $1.key }).enumerated() {
        let addresses = group.value.map(\.key).sorted()
        guard let first = addresses.first else { continue }
        let expression = addresses.map { "'\($0)'" }.joined(separator: ", ")
        blocks.append(
            serviceDNSBlock(
                discovery, addresses: discovery.records(networkID: networkID, clientAddress: first),
                forwardExternal: discovery.forwardsExternalDNS(networkID: networkID, clientAddress: first),
                view: ["  view clients\(index) {", "    expr client_ip() in [\(expression)]", "  }"]))
    }
    // Filtered blocks must precede the default network-scoped answer.
    blocks.append(
        serviceDNSBlock(
            discovery, addresses: discovery.records(networkID: networkID),
            forwardExternal: discovery.forwardsExternalDNS(networkID: networkID)))
    return blocks.joined(separator: "\n")
}

private func serviceDNSBlock(
    _ discovery: ServiceDiscovery, addresses: [String: [String]], forwardExternal: Bool, view: [String] = []
)
    -> String
{
    // CoreDNS executes template before hosts. Reserve only names absent locally.
    // Match exact names so an alias never claims every subdomain beneath it.
    var lines =
        [". {"] + view + [
            "  errors", "  reload 2s 1s", "  loadbalance", "  hosts /dev/null {",
            "    127.0.0.1 \(serviceDNSReadyName)",
        ]
    for (name, values) in addresses.sorted(by: { $0.key < $1.key }) where name != serviceDNSReadyName {
        for address in values { lines.append("    \(address) \(name)") }
    }
    lines += ["    ttl 1", "    reload 0"]
    // With no fallthrough, CoreDNS hosts returns SERVFAIL locally for unknown names.
    if forwardExternal { lines.append("    fallthrough") }
    lines.append("  }")
    let absent = discovery.reservedNames.filter { addresses[$0] == nil }.union(
        addresses.filter { $0.value.isEmpty }.keys)
    for name in absent.sorted() where name != serviceDNSReadyName {
        let escaped = name.replacingOccurrences(of: ".", with: "[.]")
        lines += [
            "  template ANY ANY \(name) {", "    match ^\(escaped)[.]$", "    rcode NXDOMAIN", "    fallthrough", "  }",
        ]
    }
    if forwardExternal { lines += ["  forward . /etc/resolv.conf {", "    max_concurrent 128", "  }"] }
    lines += ["}", ""]
    return lines.joined(separator: "\n")
}

func validateManagedDNS(_ config: JSON) throws {
    guard config["HostConfig"]["Dns"].isEmpty else { throw unsupported("custom DNS servers on a service DNS network") }
    _ = try resolverContents("127.0.0.1", config: config)
}

func validateResolverOptions(_ host: JSON) throws {
    for name in host["DnsSearch"].strings where name != "." {
        guard discoveryName(name) != nil else { throw invalid("invalid DNS search domain") }
    }
    for option in host["DnsOptions"].strings {
        guard !option.isEmpty, option.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw invalid("DNS options must be single tokens")
        }
    }
}

func resolverContents(_ address: String, config: JSON) throws -> Data {
    var ip = in_addr()
    guard inet_pton(AF_INET, address, &ip) == 1 else { throw invalid("invalid service DNS address") }
    let host = config["HostConfig"]
    try validateResolverOptions(host)
    // Padding keeps resolver updates the same length when the helper's IPv4 changes.
    // BusyBox nslookup treats trailing spaces as part of the address. Put the
    // variable padding on a comment line, leaving the nameserver token exact.
    var lines = ["nameserver " + address, String(repeating: "#", count: 16 - address.count)]
    let search = host["DnsSearch"].strings
    if !search.isEmpty { lines.append("search " + search.joined(separator: " ")) }
    let options = host["DnsOptions"].strings
    lines.append("options " + (options.isEmpty ? ["ndots:0"] : options).joined(separator: " "))
    let data = Data((lines.joined(separator: "\n") + "\n").utf8)
    guard data.count <= 4096 else { throw invalid("resolver configuration exceeds 4096 bytes") }
    return data
}

/// A single-file virtiofs export loses its target after atomic replacement.
/// Preserve its inode and update the complete, fixed-length resolver in one write.
func writeResolverFile(_ path: String, contents: Data) throws {
    let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o644)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1 else {
        throw invalid("resolver file must be an owned regular file with no hard links")
    }
    guard info.st_size == 0 || info.st_size == contents.count else { throw invalid("resolver file size changed") }
    var previous = Data(count: contents.count)
    let read = previous.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
    if read == contents.count, previous == contents { return }
    let written = contents.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
    guard written == contents.count, fchmod(fd, 0o644) == 0, fsync(fd) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

private func serviceDNSReady(_ address: String) async throws -> Bool {
    try await serviceDNSAnswers(address, name: serviceDNSReadyName, address: nil)
}

/// Whether the helper at `server` answers an A query for `name`, with `address` among the answers when given.
func serviceDNSAnswers(_ server: String, name: String, address: String?) async throws -> Bool {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .utility).async {
            continuation.resume(with: Result { try probeServiceDNS(server, name: name, address: address) })
        }
    }
}

private func probeServiceDNS(_ server: String, name: String, address expected: String?) throws -> Bool {
    func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    guard fd >= 0 else { throw failure() }
    defer { close(fd) }
    // A send the host refuses (EPIPE when a VPN blocks local networks) raises
    // SIGPIPE by default, which kills any process without the daemon's SIG_IGN.
    var noSignal: Int32 = 1
    var timeout = timeval(tv_sec: 0, tv_usec: 250_000)
    guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0,
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
    else { throw failure() }
    var peer = sockaddr_in()
    peer.sin_family = sa_family_t(AF_INET)
    peer.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    peer.sin_port = UInt16(53).bigEndian
    guard inet_pton(AF_INET, server, &peer.sin_addr) == 1 else { return false }
    let connected = withUnsafePointer(to: &peer) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0 else { throw failure() }
    let id = UInt16.random(in: 0...UInt16.max)
    var query: [UInt8] = [UInt8(id >> 8), UInt8(id & 255), 1, 0, 0, 1, 0, 0, 0, 0, 0, 0]
    for label in name.split(separator: ".") {
        query.append(UInt8(label.utf8.count))
        query += label.utf8
    }
    query += [0, 0, 1, 0, 1]
    let sent = query.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
    guard sent >= 0 else { throw failure() }
    guard sent == query.count else { return false }
    // Receive errors (timeout, ICMP port unreachable) mean the helper is not answering yet.
    var reply = [UInt8](repeating: 0, count: 512)
    let count = reply.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
    guard count >= 12, reply[0] == query[0], reply[1] == query[1], reply[2] & 0x80 != 0, reply[3] & 0x0f == 0,
        reply[6] != 0 || reply[7] != 0
    else { return false }
    guard let expected else { return true }
    var wanted = in_addr()
    guard inet_pton(AF_INET, expected, &wanted) == 1 else { return false }
    return dnsAnswerAddresses(Array(reply[0..<count])).contains(wanted.s_addr)
}

/// IPv4 addresses (network byte order) in the answer section of a DNS reply with one question.
func dnsAnswerAddresses(_ reply: [UInt8]) -> [UInt32] {
    func skipName(_ offset: inout Int) -> Bool {
        while offset < reply.count {
            let length = Int(reply[offset])
            if length & 0xc0 == 0xc0 {
                offset += 2
                return offset <= reply.count
            }
            offset += 1
            if length == 0 { return true }
            offset += length
        }
        return false
    }
    guard reply.count >= 12 else { return [] }
    let answers = Int(reply[6]) << 8 | Int(reply[7])
    var offset = 12
    guard skipName(&offset) else { return [] }
    offset += 4
    var addresses: [UInt32] = []
    for _ in 0..<answers {
        guard skipName(&offset), offset + 10 <= reply.count else { break }
        let type = Int(reply[offset]) << 8 | Int(reply[offset + 1])
        let length = Int(reply[offset + 8]) << 8 | Int(reply[offset + 9])
        offset += 10
        guard offset + length <= reply.count else { break }
        if type == 1 && length == 4 {
            addresses.append(reply[offset..<offset + 4].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        }
        offset += length
    }
    return addresses
}
