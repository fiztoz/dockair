import ContainerizationExtras
import Darwin
import Foundation
import NIOCore
import SystemPackage

func validateCreate(_ q: JSON, enginePod: Bool = false) throws {
    try checkFields(
        q,
        allowed: [
            "Image", "Cmd", "Entrypoint", "Env", "Labels", "WorkingDir", "User", "Hostname", "Domainname", "Tty",
            "OpenStdin", "StdinOnce", "AttachStdin", "AttachStdout", "AttachStderr", "ExposedPorts", "Volumes",
            "HostConfig", "NetworkingConfig", "ConsoleSize", "Healthcheck", "StopSignal", "StopTimeout",
        ])
    try validateTypes(
        q, strings: ["Image", "WorkingDir", "User", "Hostname", "Domainname", "StopSignal"],
        bools: ["Tty", "OpenStdin", "StdinOnce", "AttachStdin", "AttachStdout", "AttachStderr"],
        ints: ["StopTimeout"], arrays: ["ConsoleSize"],
        maps: ["ExposedPorts", "Volumes", "HostConfig", "NetworkingConfig", "Healthcheck"],
        stringArrays: ["Cmd", "Entrypoint", "Env"], stringMaps: ["Labels"])
    try checkReference(q["Image"].string)
    try validateStopSettings(q)
    try validateHostname(q)
    let h = q["HostConfig"]
    try validateHostSettingsDockAirHonors(h, enginePod: enginePod)
    try checkFields(
        h,
        allowed: [
            "Binds", "Mounts", "PortBindings", "PublishAllPorts", "NetworkMode", "Memory", "MemorySwappiness",
            "NanoCpus",
            "ReadonlyRootfs", "AutoRemove", "Privileged", "CapAdd", "CapDrop", "Dns", "DnsSearch", "DnsOptions",
            "Tmpfs", "ShmSize", "Init", "RestartPolicy", "LogConfig", "ConsoleSize", "ExtraHosts", "Ulimits",
            "SecurityOpt", "GroupAdd", "Links", "CgroupnsMode", "IpcMode", "Isolation", "PidsLimit", "UsernsMode",
            "MemorySwap",
        ])
    try validateTypes(
        h, strings: ["NetworkMode"], bools: ["ReadonlyRootfs", "AutoRemove", "Privileged", "Init", "PublishAllPorts"],
        ints: ["Memory", "MemorySwappiness", "NanoCpus", "ShmSize"], arrays: ["Mounts", "ConsoleSize"],
        maps: ["PortBindings", "RestartPolicy", "LogConfig"],
        stringArrays: [
            "Binds", "CapAdd", "CapDrop", "Dns", "DnsSearch", "DnsOptions", "ExtraHosts", "SecurityOpt", "GroupAdd",
            "Links",
        ],
        stringMaps: ["Tmpfs"])
    try validateExtraHosts(h["ExtraHosts"].strings, networkMode: h["NetworkMode"].string)
    let ulimits = try nativeUlimits(h)
    if enginePod {
        guard ulimits.isEmpty else { throw unsupported("ulimits in an Engine-managed pod") }
        try validateEnginePodSecurity(h)
    } else {
        _ = try noNewPrivileges(h)
    }
    _ = try supplementalGroupIDs(h)
    try validateLogConfig(h["LogConfig"])
    for console in [q["ConsoleSize"], h["ConsoleSize"]] where console != .null {
        // Docker includes its host terminal dimensions even for non-TTY detached runs.
        try validateConsoleSize(console)
    }
    if h["AutoRemove"].bool && !["", "no"].contains(h["RestartPolicy"]["Name"].string) {
        throw invalid("automatic removal cannot be combined with a restart policy")
    }
    try validateRestartPolicy(h["RestartPolicy"])
    try validateHealthcheck(q["Healthcheck"])
    if h["Memory"].int < 0 || h["NanoCpus"].int < 0 || h["ShmSize"].int < 0 {
        throw invalid("resource limits cannot be negative")
    }
    if h["MemorySwappiness"] != .null && h["MemorySwappiness"] != .integer(-1) {
        throw unsupported("memory swappiness controls")
    }
    if h["NanoCpus"].int % 1_000_000_000 != 0 { throw unsupported("fractional vCPU limits") }
    try validateNativeResources(memory: h["Memory"].int, nanoCPUs: h["NanoCpus"].int)
    try validateEnvironment(q["Env"].strings, workingDirectory: q["WorkingDir"].string)
    if q["Labels"].object.keys.contains(where: { $0.hasPrefix("io.dockair.") }) {
        throw invalid("labels prefixed io.dockair. are reserved")
    }
    for ip in h["Dns"].strings { _ = try dnsAddress(ip) }
    for destination in h["Tmpfs"].object.keys {
        guard destination.hasPrefix("/"), !destination.contains(where: { ":,\0".contains($0) }) else {
            throw invalid("invalid tmpfs destination")
        }
    }
    _ = try requestedPortBindings(q)
    for mount in h["Mounts"].array {
        try checkFields(
            mount,
            allowed: [
                "Type", "Source", "Target", "ReadOnly", "Consistency", "BindOptions", "VolumeOptions", "TmpfsOptions",
            ])
        try validateTypes(
            mount, strings: ["Type", "Source", "Target", "Consistency"], bools: ["ReadOnly"],
            maps: ["BindOptions", "VolumeOptions", "TmpfsOptions"])
        let consistency = mount["Consistency"].string
        if !consistency.isEmpty {
            guard let mode = BindConsistency(rawValue: consistency) else {
                throw unsupported("mount consistency \(consistency) for \(mount["Type"].string)")
            }
            try mode.validate(type: mount["Type"].string)
        }
    }
    let networking = q["NetworkingConfig"]
    try checkFields(networking, allowed: ["EndpointsConfig"])
    try validateTypes(networking, maps: ["EndpointsConfig"])
    try validateContainerEndpoints(networking["EndpointsConfig"])
    try validateLinkConfiguration(q, enginePod: enginePod)
}

func dnsAddress(_ ip: String) throws -> String {
    // An IPv6 zone names a host interface and cannot be carried into the guest.
    guard !ip.contains("%"), !ip.contains("\0"),
        let address = try? SocketAddress(ipAddress: ip, port: 0).ipAddress
    else {
        throw invalid("invalid DNS address")
    }
    return address
}

func supplementalGroupIDs(_ host: JSON) throws -> [UInt32] {
    var seen = Set<UInt32>()
    var groups: [UInt32] = []
    for group in host["GroupAdd"].strings {
        if let gid = Int32(group), gid >= 0 {
            if seen.insert(UInt32(gid)).inserted { groups.append(UInt32(gid)) }
        } else if group.allSatisfy({ $0.isNumber || $0 == "-" || $0 == "+" }) {
            throw invalid("supplemental group IDs must be in 0...2147483647")
        } else {
            throw unsupported("named supplemental groups (use the numeric Linux GID in --group-add)")
        }
    }
    return groups
}

func validateContainerEndpoints(_ endpoints: JSON) throws {
    // The supported Apple VM configuration accepts four network devices; five fails bootstrap.
    if endpoints.object.count > 4 {
        throw invalid("at most four container networks are supported")
    }
    for endpoint in endpoints.object.values {
        try checkFields(endpoint, allowed: ["Aliases", "Links", "NetworkID", "IPAMConfig", "GwPriority", "MacAddress"])
        try validateTypes(
            endpoint, strings: ["NetworkID", "MacAddress"], ints: ["GwPriority"], maps: ["IPAMConfig"],
            stringArrays: ["Aliases", "Links"])
        _ = try endpointMAC(endpoint)
        guard endpoint["Aliases"].array.count <= 128 else { throw invalid("at most 128 network aliases are supported") }
        for alias in endpoint["Aliases"].strings {
            guard discoveryName(alias) != nil,
                alias.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    != "dockair-dns-ready.invalid"
            else {
                throw invalid("invalid or reserved network alias: \(alias)")
            }
        }
        if !endpoint["IPAMConfig"].isEmpty { throw unsupported("static container IP addresses") }
    }
}

func endpointMAC(_ endpoint: JSON) throws -> MACAddress? {
    let text = endpoint["MacAddress"].string
    guard !text.isEmpty else { return nil }
    guard let mac = try? MACAddress(text), mac.value != 0, mac.value & (1 << 40) == 0 else {
        throw invalid("a container network requires a nonzero 48-bit unicast MAC address")
    }
    return mac
}

/// Moby keeps the create request in order, including bare names, then appends missing image defaults.
func mergedImageEnvironment(_ configured: [String], image: [String]) -> [String] {
    guard !configured.isEmpty else { return image }
    var names = Set(configured.map { $0.prefix { $0 != "=" } })
    return configured + image.filter { names.insert($0.prefix { $0 != "=" }).inserted }
}

/// Moby's ReplaceOrAppendEnvValues can unset its daemon defaults. For other keys it appends
/// assignments and ignores bare names. runc then keeps the last assignment for each key.
/// A key with only a bare name must still mask its image default when the runtime loads the image.
func processEnvironmentOverrides(_ entries: [String], tty: Bool) -> [String: String?] {
    let defaults: Set<String> = tty ? ["PATH", "HOSTNAME", "TERM"] : ["PATH", "HOSTNAME"]
    var overrides: [String: String?] = [:]
    for entry in entries {
        if let equals = entry.firstIndex(of: "=") {
            overrides[String(entry[..<equals])] = String(entry[entry.index(after: equals)...])
        } else if overrides[entry] == nil || defaults.contains(entry) {
            overrides.updateValue(nil, forKey: entry)
        }
    }
    return overrides
}

func mergeImageConfig(_ config: inout JSON, image: JSON) {
    var exposed = image["ExposedPorts"].object
    exposed.merge(config["ExposedPorts"].object, uniquingKeysWith: { _, new in new })
    if !exposed.isEmpty { config["ExposedPorts"] = .object(exposed) }
    if config["WorkingDir"].isEmpty, !image["WorkingDir"].isEmpty { config["WorkingDir"] = image["WorkingDir"] }
    if config["User"].isEmpty, !image["User"].isEmpty { config["User"] = image["User"] }
    if !image["Env"].isEmpty {
        config["Env"] = .strings(mergedImageEnvironment(config["Env"].strings, image: image["Env"].strings))
    }
    if !image["Labels"].isEmpty {
        var labels = image["Labels"].stringMap
        for (key, value) in config["Labels"].stringMap { labels[key] = value }
        config["Labels"] = .strings(labels)
    }
}

/// Docker distinguishes an omitted entrypoint, an empty array, and the explicit [""] reset.
func mergeProcessDefaults(_ config: inout JSON, image: JSON) throws {
    var entrypoint = config["Entrypoint"].strings
    var command = config["Cmd"].strings
    if entrypoint.isEmpty {
        if command.isEmpty { command = image["Cmd"].strings }
        if config["Entrypoint"] == .null { entrypoint = image["Entrypoint"].strings }
    }
    if entrypoint == [""] { entrypoint = [] }
    let executable = (entrypoint + command).first
    guard let executable, !executable.isEmpty else { throw invalid("no command specified") }
    guard (entrypoint + command).allSatisfy({ !$0.contains("\0") }) else {
        throw invalid("command arguments cannot contain NUL")
    }
    config["Entrypoint"] = .strings(entrypoint)
    config["Cmd"] = .strings(command)
}

func validateEnvironment(_ environment: [String], workingDirectory: String) throws {
    if !workingDirectory.isEmpty && (!workingDirectory.hasPrefix("/") || workingDirectory.contains("\0")) {
        throw invalid("working directory must be absolute")
    }
    // A bare NAME unsets that variable, as in Moby's `ReplaceOrAppendEnvValues` (Compose sends one
    // for a listed variable that is not set). It never reaches Apple, which would read the host's.
    for entry in environment {
        guard !entry.isEmpty, !entry.hasPrefix("="), !entry.contains("\0") else {
            throw invalid("environment entries must be NAME=value or NAME")
        }
    }
}

func nativeNetwork(_ name: String) throws -> String {
    if ["", "default", "bridge"].contains(name) { return "default" }
    if name == "none" { return name }
    if name == "host" || name.contains(":") { throw unsupported("host networking or container network sharing") }
    try checkName(name)
    return name
}

func resolveContainerNetwork(_ config: inout JSON, networks: [String: JSON], composeProject: String? = nil) throws
    -> String
{
    func resolve(_ reference: String) throws -> String {
        // Older stores may already have a managed network named after the built-in Docker ID.
        if reference == "dockair-default", !networks.values.contains(where: { $0["Name"].string == reference }) {
            return "default"
        }
        return try nativeNetwork(networks[reference]?["Name"].string ?? reference)
    }
    let hostMode = config["HostConfig"]["NetworkMode"].string
    // Docker Compose sends `network_mode: service:db` as `container:<id>`. Separate VMs cannot share
    // a network namespace; a gateway that runs the project as one Compose pod can.
    if hostMode.hasPrefix("container:"), let project = composeProject,
        (try? ComposePodPlan.validateProjectName(project)) != nil
    {
        throw unsupported(
            "container network sharing (Compose network_mode: service or container) on a stock gateway; "
                + "run Compose project \(project) on its own gateway started with DOCKAIR_ENGINE_POD_PROJECT=\(project)"
        )
    }
    var network = try resolve(hostMode)
    let endpoints = config["NetworkingConfig"]["EndpointsConfig"].object
    var normalized: [String: JSON] = [:]
    for (reference, endpoint) in endpoints.sorted(by: { $0.key < $1.key }) {
        let selected = try resolve(reference)
        if selected == "none" { throw unsupported("network endpoints with network mode none") }
        let key = selected == "default" ? "bridge" : selected
        guard normalized[key] == nil else { throw invalid("duplicate container network: \(selected)") }
        let owned = networks.values.first { $0["Name"].string == selected }
        if endpoints.count > 1 && owned == nil && selected != "default" {
            throw unsupported("multiple networks require the built-in bridge or DockAir-created networks")
        }
        if !endpoint["NetworkID"].isEmpty {
            guard
                endpoint["NetworkID"].string == owned?["ID"].string
                    || (selected == "default" && endpoint["NetworkID"].string == "dockair-default")
            else {
                throw invalid("endpoint NetworkID does not match the selected network")
            }
        }
        if !endpoint["Aliases"].isEmpty && owned == nil {
            throw unsupported("aliases require a DockAir-created network")
        }
        normalized[key] = endpoint
    }
    if !normalized.isEmpty {
        if hostMode.isEmpty {
            network = try nativeNetwork(normalized.keys.sorted()[0])
        } else if normalized[network == "default" ? "bridge" : network] == nil {
            throw unsupported("mismatched NetworkMode and EndpointsConfig")
        }
        var networking = config["NetworkingConfig"]
        networking["EndpointsConfig"] = .object(normalized)
        config["NetworkingConfig"] = networking
    }
    var host = config["HostConfig"]
    host["NetworkMode"] = .string(network == "default" ? "bridge" : network)
    config["HostConfig"] = host
    if networks.values.contains(where: { $0["Name"].string == network || normalized[$0["Name"].string] != nil }) {
        try validateManagedDNS(config)
        for target in tmpfsTargets(config) {
            if ["/", "/etc", "/etc/resolv.conf"].contains(FilePath(target).lexicallyNormalized().string) {
                throw unsupported("tmpfs mounts over the managed resolver file")
            }
        }
    }
    return network
}

func containerState(_ native: JSON) -> String {
    switch native["status"]["state"].string {
    case "running", "stopping": "running"
    case "stopped": native["status"]["startedDate"].isEmpty ? "created" : "exited"
    default: "created"
    }
}
func containerState(_ native: JSON?) -> String { native.map(containerState) ?? "dead" }

/// Apple Container 1.8.0 ContainersService.loadAtBoot (lines 144–151) restores
/// stopped containers without a start date. Our saved start proves prior use,
/// but not an exit code or that a different, dated run is ours.
func undatedNativeStop(_ record: ContainerRecord, _ native: JSON?) -> Bool {
    guard let native, native["status"]["startedDate"] == .null else { return false }
    return stoppedObservedRun(record, native)
}

/// A failed wait is not an exit. Require an owned, stopped VM and evidence
/// of the saved run, including the special undated snapshot after API reload.
func stoppedObservedRun(_ record: ContainerRecord, _ native: JSON) -> Bool {
    guard let started = record.observedStart, !started.isEmpty,
        native["id"].string == record.runtimeName,
        native["configuration"]["labels"]["io.dockair.id"].string == record.id,
        native["status"]["state"].string == "stopped"
    else { return false }
    let date = native["status"]["startedDate"]
    return date == .null || date == .string(started)
}

/// Native wait can complete before microVM teardown changes its snapshot state.
/// A confirmed exit for this exact start takes precedence in Docker responses.
func dockerContainerState(_ record: ContainerRecord, _ native: JSON?) -> String {
    if native != nil, record.restartPending { return "restarting" }
    if undatedNativeStop(record, native) { return "exited" }
    let state = containerState(native)
    if state == "running", record.exitCode != nil, let started = record.observedStart,
        started == native?["status"]["startedDate"].optionalString
    {
        return "exited"
    }
    return state
}

func containerNetworkNames(_ record: ContainerRecord) -> Set<String> {
    var names: Set<String> = []
    let mode = record.config["HostConfig"]["NetworkMode"].string
    if !mode.isEmpty { names.insert(["bridge", "default"].contains(mode) ? "default" : mode) }
    for name in record.config["NetworkingConfig"]["EndpointsConfig"].object.keys {
        names.insert(["bridge", "default"].contains(name) ? "default" : name)
    }
    if names.isEmpty { names.insert("default") }
    return names
}

extension ContainerRecord {
    var hasOnlyInternalNetworks: Bool {
        guard let internalAttachments else { return false }
        let names = containerNetworkNames(self).map { $0 == "default" ? "bridge" : $0 }
        return Set(names).isSubset(of: internalAttachments)
    }
}

/// Docker names and IDs for the persisted creation membership: `bridge` is
/// `dockair-default`, unmanaged Apple networks use their names as IDs, and
/// DockAir exposes no ID for `none`.
func containerNetworkIdentities(_ record: ContainerRecord, networks: [String: JSON]) -> [(name: String, id: String)] {
    containerNetworkNames(record).sorted().map { name in
        switch name {
        case "default": ("bridge", "dockair-default")
        case "none": ("none", "")
        default: (name, networks.values.first { $0["Name"].string == name }?["ID"].string ?? name)
        }
    }
}

/// Apple installs the guest default route on its first NIC. With endpoint gateway priorities,
/// equal IPv4 bridge candidates are ordered by Docker network name, independently of NetworkMode.
/// Host-only attachments cannot provide egress. Records predating this selection keep their native order.
func containerNetworkOrder(_ record: ContainerRecord, primary: String) -> [String] {
    let endpoints = record.config["NetworkingConfig"]["EndpointsConfig"].object
    let primaryKey = primary == "default" ? "bridge" : primary
    let names = Set(endpoints.keys.map { $0 == "default" ? "bridge" : $0 }).union([primaryKey])
    let routed = names.subtracting(record.internalAttachments ?? [])
    let candidates = routed.isEmpty ? names : routed
    var first = candidates.contains(primaryKey) ? primaryKey : candidates.min() ?? primaryKey
    if endpoints.values.contains(where: { $0["GwPriority"] != .null }) {
        first =
            candidates.min {
                let a = endpoints[$0]?["GwPriority"].int ?? 0
                let b = endpoints[$1]?["GwPriority"].int ?? 0
                return a == b ? $0 < $1 : a > b
            } ?? primaryKey
    }
    return ([first] + names.subtracting([first]).sorted()).map { $0 == "bridge" ? "default" : $0 }
}

func primaryServiceDNSNetwork(_ record: ContainerRecord, networks: [String: JSON]) -> JSON? {
    let primary = record.config["HostConfig"]["NetworkMode"].string
    if let managed = networks[primary] ?? networks.values.first(where: { $0["Name"].string == primary }) {
        return managed
    }
    let names = containerNetworkNames(record)
    return networks.values.filter { names.contains($0["Name"].string) || names.contains($0["ID"].string) }
        .min { $0["Name"].string < $1["Name"].string }
}

func processFields(_ record: ContainerRecord, _ native: JSON?) -> (executable: JSON, arguments: JSON, environment: JSON)
{
    if let process = native?["configuration"]["initProcess"], process["executable"] != .null {
        return (process["executable"], process["arguments"], process["environment"])
    }
    let argv = record.config["Entrypoint"].strings + record.config["Cmd"].strings
    return (
        .string(argv.first ?? ""), .strings(Array(argv.dropFirst())),
        record.config["Env"].isEmpty ? [] : record.config["Env"]
    )
}
func dockerPorts(_ record: ContainerRecord) -> (JSON, JSON) {
    if record.hasOnlyInternalNetworks { return ([], [:]) }
    var bindings: [String: JSON] = record.config["ExposedPorts"].object.mapValues { _ in .null }
    bindings.merge(record.config["HostConfig"]["PortBindings"].object, uniquingKeysWith: { _, new in new })
    bindings = bindings.mapValues { value in
        guard case .array(let values) = value else { return value }
        return .array(
            values.map { value in
                var binding = value
                binding["HostIp"] = .string(value["HostIp"].optionalString ?? "0.0.0.0")
                return binding
            })
    }
    var ports: [JSON] = []
    for (key, values) in bindings.sorted(by: { $0.key < $1.key }) {
        let parts = key.split(separator: "/")
        guard parts.count == 2, let port = Int64(parts[0]) else { continue }
        if values.array.isEmpty { ports.append(["PrivatePort": .integer(port), "Type": .string(String(parts[1]))]) }
        for value in values.array {
            ports.append([
                "IP": .string(value["HostIp"].optionalString ?? "0.0.0.0"), "PrivatePort": .integer(port),
                "PublicPort": .integer(Int64(value["HostPort"].string) ?? 0), "Type": .string(String(parts[1])),
            ])
        }
    }
    return (.array(ports), .object(bindings))
}

func networkSettings(_ record: ContainerRecord, _ native: JSON?, networks: [String: JSON]) -> JSON {
    var connections: [String: JSON] = [:]
    var address = ""
    var gateway = ""
    if record.serviceDNSPath != nil {
        for network in networks.values
        where !containerNetworkNames(record).isDisjoint(with: [network["ID"].string, network["Name"].string]) {
            let name = network["Name"].string
            let aliases = record.config["NetworkingConfig"]["EndpointsConfig"][name]["Aliases"].strings
            connections[name] = [
                "NetworkID": network["ID"], "EndpointID": .string(record.id), "IPAddress": "", "Gateway": "",
                "IPPrefixLen": 0,
                "Aliases": .strings(aliases),
                "DNSNames": .strings(Array(Set([record.name, String(record.id.prefix(12))] + aliases)).sorted()),
            ]
        }
    }
    // Like Moby, keep configured endpoints without operational data while a
    // container is created or stopped; Apple clears attachments at stop.
    for (name, id) in containerNetworkIdentities(record, networks: networks) where connections[name] == nil {
        connections[name] = [
            "NetworkID": .string(id), "EndpointID": "", "Gateway": "", "IPAddress": "", "IPPrefixLen": 0,
            "MacAddress": "",
        ]
    }
    let endpoints = record.config["NetworkingConfig"]["EndpointsConfig"].object
    for (name, endpoint) in endpoints {
        if !endpoint["Links"].isEmpty { connections[name]?["Links"] = endpoint["Links"] }
        if endpoint["GwPriority"] != .null { connections[name]?["GwPriority"] = endpoint["GwPriority"] }
        if !endpoint["MacAddress"].string.isEmpty { connections[name]?["MacAddress"] = endpoint["MacAddress"] }
    }
    let mode = record.config["HostConfig"]["NetworkMode"].string
    let gatewayNetwork = containerNetworkOrder(record, primary: mode == "bridge" ? "default" : mode).first
    for attachment in native?["status"]["networks"].array ?? [] {
        var name = attachment["network"].string
        var id = name
        if name == "default" {
            name = "bridge"
            id = "dockair-default"
        } else if let network = networks.values.first(where: { $0["Name"].string == name }) {
            id = network["ID"].string
        }
        let parts = attachment["ipv4Address"].string.split(separator: "/")
        let attachmentAddress = parts.first.map(String.init) ?? ""
        let attachmentGateway = attachment["ipv4Gateway"].string
        if address.isEmpty || attachment["network"].string == gatewayNetwork {
            address = attachmentAddress
            gateway = attachmentGateway
        }
        var connection = connections[name] ?? [:]
        for (key, value) in JSON.object([
            "NetworkID": .string(id), "EndpointID": .string(record.id), "Gateway": .string(attachmentGateway),
            "IPAddress": .string(attachmentAddress),
            "IPPrefixLen": .integer(parts.count > 1 ? Int64(parts[1]) ?? 0 : 0),
            "MacAddress": attachment["macAddress"],
        ]).object { connection[key] = value }
        connections[name] = connection
    }
    return [
        "Networks": .object(connections), "Ports": dockerPorts(record).1, "IPAddress": .string(address),
        "Gateway": .string(gateway),
    ]
}

/// go-units v0.5.0 `HumanDuration` (duration.go), which Moby uses for container status.
func humanDuration(_ interval: TimeInterval) -> String {
    let seconds = Int(interval)
    let minutes = Int(interval / 60)
    let hours = Int(interval / 3600 + 0.5)
    if seconds < 1 { return "Less than a second" }
    if seconds == 1 { return "1 second" }
    if seconds < 60 { return "\(seconds) seconds" }
    if minutes == 1 { return "About a minute" }
    if minutes < 60 { return "\(minutes) minutes" }
    if hours == 1 { return "About an hour" }
    if hours < 48 { return "\(hours) hours" }
    if hours < 24 * 7 * 2 { return "\(hours / 24) days" }
    if hours < 24 * 30 * 2 { return "\(hours / 24 / 7) weeks" }
    if hours < 24 * 365 * 2 { return "\(hours / 24 / 30) months" }
    return "\(Int(interval / 3600) / 24 / 365) years"
}

func runningStatusText(started: String?, health: JSON?) -> String {
    var status = "Up"
    if let date = started.flatMap(parsedDate) { status += " " + humanDuration(Date().timeIntervalSince(date)) }
    guard let health else { return status }
    let value = health["Status"].string
    return status + " (" + (value == "starting" ? "health: starting" : value) + ")"
}

/// Moby v26.1.0 `State.String` (container/state.go:76). An exit this daemon did not observe,
/// or one saved from an earlier run, has no code or time to report.
func containerStatusText(_ record: ContainerRecord, _ native: JSON?, state: String, health: JSON?) -> String {
    let started = native?["status"]["startedDate"].optionalString
    switch state {
    case "running": return runningStatusText(started: started, health: health)
    case "dead": return "Dead"
    case "exited", "restarting":
        let name = state == "exited" ? "Exited" : "Restarting"
        guard record.observedStart == started, let code = record.exitCode else { return name }
        guard let finished = record.finishedAt.flatMap(parsedDate) else { return "\(name) (\(code))" }
        return "\(name) (\(code)) \(humanDuration(Date().timeIntervalSince(finished))) ago"
    default: return "Created"
    }
}

func containerSummary(_ record: ContainerRecord, _ native: JSON?, networks: [String: JSON], health: JSON? = nil) -> JSON
{
    let state = dockerContainerState(record, native)
    let process = processFields(record, native)
    let status = containerStatusText(record, native, state: state, health: health)
    let mode = record.config["HostConfig"]["NetworkMode"].string
    return [
        "Id": .string(record.id), "Names": [.string("/" + record.name)], "Image": record.config["Image"],
        "ImageID": native?["configuration"]["image"]["descriptor"]["digest"] ?? "",
        "Command": .string(([process.executable.string] + process.arguments.strings).joined(separator: " ")),
        "Created": .integer(unixDate(record.created)), "State": .string(state), "Status": .string(status),
        "Labels": record.config["Labels"].isEmpty ? [:] : record.config["Labels"], "Ports": dockerPorts(record).0,
        "Mounts": .array(record.mounts.map(\.docker)),
        "HostConfig": ["NetworkMode": .string(mode.isEmpty ? "bridge" : mode)],
        "NetworkSettings": networkSettings(record, native, networks: networks),
    ]
}

func containerInspect(_ record: ContainerRecord, _ native: JSON?, networks: [String: JSON], health: JSON? = nil) -> JSON
{
    let state = dockerContainerState(record, native)
    let process = processFields(record, native)
    var config = record.config
    // Config.Env includes bare unset markers that the guest's effective environment cannot contain.
    config["Env"] = .strings(mergedImageEnvironment(config["Env"].strings, image: process.environment.strings))
    // Moby merges the image's STOPSIGNAL into the container config at create; Apple stored it.
    if config["StopSignal"].string.isEmpty, let signal = native?["configuration"]["stopSignal"].optionalString,
        !signal.isEmpty
    {
        config["StopSignal"] = .string(signal)
    }
    var host = config["HostConfig"]
    if host["NetworkMode"].string.isEmpty { host["NetworkMode"] = "bridge" }
    // Moby fills in its default driver; log viewers read the type to decide whether logs are readable.
    if host["LogConfig"]["Type"].string.isEmpty {
        host["LogConfig"] = [
            "Type": "json-file", "Config": host["LogConfig"]["Config"].isEmpty ? [:] : host["LogConfig"]["Config"],
        ]
    }
    config["HostConfig"] = host
    let observed = native == nil || record.observedStart == native?["status"]["startedDate"].optionalString
    let exit = observed ? record.exitCode : nil
    let code: Int64 = state == "running" || state == "created" ? 0 : Int64(exit ?? -1)
    let error: String
    if native == nil {
        error = "Native container is missing; remove this container to reconcile DockAir metadata."
    } else if state == "exited" && exit == nil {
        error = "Exit status was not observed by this DockAir daemon."
    } else {
        error = ""
    }
    var result: JSON = [
        "Id": .string(record.id), "Name": .string("/" + record.name), "Created": .string(record.created),
        "Path": process.executable, "Args": process.arguments,
        "Image": native?["configuration"]["image"]["descriptor"]["digest"] ?? record.config["Image"],
        "Platform": "linux", "Driver": "apple-container", "RestartCount": .integer(Int64(record.restartCount)),
        "Mounts": .array(record.mounts.map(\.docker)),
        "Config": config, "HostConfig": config["HostConfig"],
        "NetworkSettings": networkSettings(record, native, networks: networks),
        "State": [
            "Status": .string(state), "Running": .bool(state == "running" || state == "restarting"), "Paused": false,
            "Restarting": .bool(state == "restarting"),
            "OOMKilled": false, "Dead": .bool(state == "dead"), "Pid": 0, "ExitCode": .integer(code),
            "Error": .string(error),
            "StartedAt": .string(
                native?["status"]["startedDate"].optionalString ?? record.observedStart ?? "0001-01-01T00:00:00Z"),
            "FinishedAt": .string(observed ? record.finishedAt ?? "0001-01-01T00:00:00Z" : "0001-01-01T00:00:00Z"),
        ],
    ]
    if let manifest = record.imageManifest, let native, manifest.matches(native, owner: record.id) {
        result["ImageManifestDescriptor"] = manifest.descriptor
    }
    if let health { result["State"]["Health"] = health }
    return result
}

/// Moby keeps one image per platform and uses it whatever its platform; Apple
/// keeps every pulled variant. With no platform requested, the host's
/// linux/arm64 wins, then linux/amd64, which runs under Rosetta.
func imageVariant(_ image: JSON, platform: String = "") -> JSON? {
    for candidate in platform.isEmpty ? ["linux/arm64", "linux/amd64"] : [platform] {
        if let variant = image["variants"].array.first(where: { variantPlatform($0) == candidate }) { return variant }
    }
    return nil
}
let defaultImagePlatforms = "linux/arm64 or linux/amd64"
/// The variant a new container runs. A 32-bit x86 image is kept and inspectable, but Rosetta
/// runs only 64-bit x86 programs (Apple registers its binfmt handler for ELFCLASS64 x86-64), so
/// refusing with that reason stops the Docker CLI from retrying the create with a pull.
func runnableImageVariant(_ image: JSON, platform: String) throws -> JSON {
    if let variant = imageVariant(image, platform: platform) { return variant }
    if platform.isEmpty, storedImageVariant(image) != nil {
        throw unsupported(
            "platform linux/386 (32-bit x86): Apple Container runs linux/arm64, and linux/amd64 under Rosetta,"
                + " which runs 64-bit x86 programs only")
    }
    throw missing("image platform", platform.isEmpty ? defaultImagePlatforms : platform)
}
let storedImagePlatforms = "linux/arm64, linux/amd64 or linux/386"
// A cross-built artifact has inspectable metadata even when this Mac cannot start it.
func storedImageVariant(_ image: JSON, platform: String = "") -> JSON? {
    if let selected = imageVariant(image, platform: platform) { return selected }
    return platform.isEmpty ? imageVariant(image, platform: "linux/386") : nil
}
func variantPlatform(_ variant: JSON) -> String {
    variant["platform"]["os"].string + "/" + variant["platform"]["architecture"].string
}
/// Docker's split of one store name: tagged names are RepoTags, digest
/// references are RepoDigests. Docker CLI 29 drops images whose RepoTags hold
/// a digest reference, so digest-only names must appear only in RepoDigests.
/// Both use familiar names (`alpine:3.22`), as Moby v26.1.0 does with `FamiliarString`
/// (api/server/router/image/image_routes.go:317-325, daemon/containerd/image_list.go:145).
func imageRepoReferences(_ name: String) -> (tags: JSON, digests: JSON) {
    if name.isEmpty || name.contains("<none>") || name.hasPrefix("sha256:") { return ([], []) }
    let parts = name.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
    let named = familiarImageName(parts[0])
    guard parts.count == 2 else { return ([.string(named)], []) }
    let repository = imageRepository(named)
    let tagged = repository != named
    return (tagged ? [.string(named)] : [], [.string(repository + "@" + parts[1])])
}
func imageSummary(_ image: JSON) -> JSON {
    let variant = storedImageVariant(image) ?? .null
    let references = imageRepoReferences(image["configuration"]["name"].string)
    // Keep summaries consistent with time filtering, including floor seconds before the epoch.
    // Preserve legacy unfiltered fallback behavior if creation metadata cannot be established.
    let created =
        (try? imageListCreationTime(image))?.seconds ?? unixDate(image["configuration"]["creationDate"].string)
    return [
        "Id": image["configuration"]["descriptor"]["digest"], "ParentId": "",
        "RepoTags": references.tags,
        "RepoDigests": references.digests, "Created": .integer(created),
        "Size": variant["size"], "SharedSize": -1, "VirtualSize": variant["size"],
        "Labels": variant["config"]["config"]["Labels"].isEmpty ? [:] : variant["config"]["config"]["Labels"],
        "Containers": -1,
    ]
}
func imageInspect(_ image: JSON, platform: String) throws -> JSON {
    guard let variant = storedImageVariant(image, platform: platform) else {
        throw missing("image platform", platform.isEmpty ? storedImagePlatforms : platform)
    }
    let references = imageRepoReferences(image["configuration"]["name"].string)
    let rootFS = variant["config"]["rootfs"]
    return [
        "Id": image["configuration"]["descriptor"]["digest"], "RepoTags": references.tags,
        "RepoDigests": references.digests,
        "Created": variant["config"]["created"], "Size": variant["size"], "VirtualSize": variant["size"],
        "Architecture": variant["platform"]["architecture"], "Os": variant["platform"]["os"],
        "Variant": variant["platform"]["variant"],
        "Config": variant["config"]["config"],
        "RootFS": rootFS == .null ? .null : ["Type": rootFS["type"], "Layers": rootFS["diff_ids"]],
        "GraphDriver": ["Name": "apple-container", "Data": [:]],
    ]
}
