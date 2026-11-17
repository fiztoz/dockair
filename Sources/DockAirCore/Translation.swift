import Darwin
import Foundation
import SystemPackage

func validateCreate(_ q: JSON) throws {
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
    try checkFields(
        h,
        allowed: [
            "Binds", "Mounts", "PortBindings", "PublishAllPorts", "NetworkMode", "Memory", "MemorySwappiness",
            "NanoCpus",
            "ReadonlyRootfs", "AutoRemove", "Privileged", "CapAdd", "CapDrop", "Dns", "DnsSearch", "DnsOptions",
            "Tmpfs", "ShmSize", "Init", "RestartPolicy", "LogConfig", "ConsoleSize", "ExtraHosts", "Ulimits",
            "SecurityOpt",
        ])
    try validateTypes(
        h, strings: ["NetworkMode"], bools: ["ReadonlyRootfs", "AutoRemove", "Privileged", "Init", "PublishAllPorts"],
        ints: ["Memory", "MemorySwappiness", "NanoCpus", "ShmSize"], arrays: ["Mounts", "ConsoleSize"],
        maps: ["PortBindings", "RestartPolicy", "LogConfig"],
        stringArrays: ["Binds", "CapAdd", "CapDrop", "Dns", "DnsSearch", "DnsOptions", "ExtraHosts", "SecurityOpt"],
        stringMaps: ["Tmpfs"])
    try validateExtraHosts(h["ExtraHosts"].strings, networkMode: h["NetworkMode"].string)
    _ = try nativeUlimits(h)
    _ = try noNewPrivileges(h)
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
    for ip in h["Dns"].strings {
        var v4 = in_addr()
        var v6 = in6_addr()
        guard inet_pton(AF_INET, ip, &v4) == 1 || inet_pton(AF_INET6, ip, &v6) == 1 else {
            throw invalid("invalid DNS address")
        }
    }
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
        // Dev Containers requests cached workspace binds. This advisory hint keeps
        // Apple's ordinary VirtioFS behavior; it does not select a new cache policy.
        if !mount["Consistency"].isEmpty
            && !(mount["Type"].string == "bind" && mount["Consistency"].string == "cached")
        {
            throw unsupported("mount consistency \(mount["Consistency"].string) for \(mount["Type"].string)")
        }
    }
    let networking = q["NetworkingConfig"]
    try checkFields(networking, allowed: ["EndpointsConfig"])
    try validateTypes(networking, maps: ["EndpointsConfig"])
    // The supported Apple VM configuration accepts four network devices; five fails bootstrap.
    if networking["EndpointsConfig"].object.count > 4 {
        throw invalid("at most four container networks are supported")
    }
    for endpoint in networking["EndpointsConfig"].object.values {
        try checkFields(endpoint, allowed: ["Aliases", "NetworkID", "IPAMConfig"])
        try validateTypes(endpoint, strings: ["NetworkID"], maps: ["IPAMConfig"], stringArrays: ["Aliases"])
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

func mergeImageConfig(_ config: inout JSON, image: JSON) {
    var exposed = image["ExposedPorts"].object
    exposed.merge(config["ExposedPorts"].object, uniquingKeysWith: { _, new in new })
    if !exposed.isEmpty { config["ExposedPorts"] = .object(exposed) }
    if config["WorkingDir"].isEmpty, !image["WorkingDir"].isEmpty { config["WorkingDir"] = image["WorkingDir"] }
    if config["User"].isEmpty, !image["User"].isEmpty { config["User"] = image["User"] }
    if !image["Env"].isEmpty {
        var env: [String: String] = [:]
        var unset: [String] = []
        for entry in image["Env"].strings + config["Env"].strings {
            let parts = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 {
                env[String(parts[0])] = String(parts[1])
            } else {
                // Moby's `merge` keeps the bare name and skips the image's value for it.
                env[entry] = nil
                if !unset.contains(entry) { unset.append(entry) }
            }
        }
        config["Env"] = .strings(env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" } + unset)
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

func resolveContainerNetwork(_ config: inout JSON, networks: [String: JSON]) throws -> String {
    func resolve(_ reference: String) throws -> String {
        try nativeNetwork(networks[reference]?["Name"].string ?? reference)
    }
    let hostMode = config["HostConfig"]["NetworkMode"].string
    var network = try resolve(hostMode)
    let endpoints = config["NetworkingConfig"]["EndpointsConfig"].object
    var normalized: [String: JSON] = [:]
    for (reference, endpoint) in endpoints.sorted(by: { $0.key < $1.key }) {
        let selected = try resolve(reference)
        if selected == "none" { throw unsupported("network endpoints with network mode none") }
        let key = selected == "default" ? "bridge" : selected
        guard normalized[key] == nil else { throw invalid("duplicate container network: \(selected)") }
        let owned = networks.values.first { $0["Name"].string == selected }
        if endpoints.count > 1 && owned == nil {
            throw unsupported("multiple networks require DockAir-created networks")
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
    if networks.values.contains(where: { $0["Name"].string == network }) {
        if !host["Dns"].isEmpty { throw unsupported("custom DNS servers on a service DNS network") }
        for target in tmpfsTargets(config) {
            if ["/", "/etc", "/etc/resolv.conf"].contains(FilePath(target).lexicallyNormalized().string) {
                throw unsupported("tmpfs mounts over the managed resolver file")
            }
        }
        _ = try resolverContents("127.0.0.1", config: config)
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

/// Native wait can complete before microVM teardown changes its snapshot state.
/// A confirmed exit for this exact start takes precedence in Docker responses.
func dockerContainerState(_ record: ContainerRecord, _ native: JSON?) -> String {
    if native != nil, record.restartPending { return "restarting" }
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

/// Keep the selected primary interface first; JSON object order is not significant.
func containerNetworkOrder(_ record: ContainerRecord, primary: String) -> [String] {
    let additional = record.config["NetworkingConfig"]["EndpointsConfig"].object.keys.map {
        ["bridge", "default"].contains($0) ? "default" : $0
    }
    return [primary] + Set(additional).subtracting([primary]).sorted()
}

func primaryServiceDNSNetwork(_ record: ContainerRecord, networks: [String: JSON]) -> JSON? {
    let primary = record.config["HostConfig"]["NetworkMode"].string
    return networks[primary] ?? networks.values.first { $0["Name"].string == primary }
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
        if address.isEmpty || name == record.config["HostConfig"]["NetworkMode"].string {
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

func containerSummary(_ record: ContainerRecord, _ native: JSON?, networks: [String: JSON], health: JSON? = nil) -> JSON
{
    let state = dockerContainerState(record, native)
    let process = processFields(record, native)
    var status =
        state == "running"
        ? "Up"
        : state == "restarting" ? "Restarting" : state == "exited" ? "Exited" : state == "dead" ? "Dead" : "Created"
    if state == "running", let health { status += " (\(health["Status"].string))" }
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
    config["Env"] = process.environment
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
func variantPlatform(_ variant: JSON) -> String {
    variant["platform"]["os"].string + "/" + variant["platform"]["architecture"].string
}
/// Docker's split of one store name: tagged names are RepoTags, digest
/// references are RepoDigests. Docker CLI 29 drops images whose RepoTags hold
/// a digest reference, so digest-only names must appear only in RepoDigests.
func imageRepoReferences(_ name: String) -> (tags: JSON, digests: JSON) {
    if name.isEmpty || name.contains("<none>") || name.hasPrefix("sha256:") { return ([], []) }
    let parts = name.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 2 else { return ([.string(name)], []) }
    let repository = imageRepository(parts[0])
    let tagged = repository != parts[0]
    return (tagged ? [.string(parts[0])] : [], [.string(repository + "@" + parts[1])])
}
func imageSummary(_ image: JSON) -> JSON {
    let variant = imageVariant(image) ?? .null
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
    guard let variant = imageVariant(image, platform: platform) else {
        throw missing("image platform", platform.isEmpty ? defaultImagePlatforms : platform)
    }
    let references = imageRepoReferences(image["configuration"]["name"].string)
    return [
        "Id": image["configuration"]["descriptor"]["digest"], "RepoTags": references.tags,
        "RepoDigests": references.digests,
        "Created": variant["config"]["created"], "Size": variant["size"], "VirtualSize": variant["size"],
        "Architecture": variant["platform"]["architecture"], "Os": variant["platform"]["os"],
        "Variant": variant["platform"]["variant"],
        "Config": variant["config"]["config"], "RootFS": variant["config"]["rootfs"],
        "GraphDriver": ["Name": "apple-container", "Data": [:]],
    ]
}
