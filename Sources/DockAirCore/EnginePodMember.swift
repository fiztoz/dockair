import Crypto
import Foundation
import SystemPackage

/// The immutable guest inputs for one Docker create, and the Docker configuration to use for inspect.
/// Network and volume identities come exclusively from the gateway's same-home receipts.
struct EnginePodMember: Sendable {
    let service: String
    let configuration: JSON
    let member: JSON
    let networkKeys: [String: String]  // physical name -> logical Compose key
    let anonymousVolumeNames: [String: String]  // guest destination -> volume name

    init(
        configuration request: JSON, containerName: String, containerID: String, project: String, imageConfig: JSON,
        platform: String, networks: [String: JSON], volumes: [String: JSON], namespaceOwners: [String: String],
        inheritedAnonymous: [String: String] = [:], externalDirectory: (String) throws -> JSON? = { _ in nil }
    ) throws {
        try ComposePodPlan.validateProjectName(project)
        try checkName(containerName, limit: nil)
        guard Self.isDigest(containerID) else { throw invalid("invalid pod Docker container ID") }
        guard ["", "linux/arm64", "linux/arm64/v8"].contains(platform) else {
            throw unsupported("a non-ARM64 image in an Engine-managed pod")
        }
        var config = request
        // Moby's port binding treats an explicitly empty HostIp as the default wildcard.
        for (port, bindings) in request["HostConfig"]["PortBindings"].object where !bindings.array.isEmpty {
            config["HostConfig"]["PortBindings"][port] = .array(
                bindings.array.map { binding in
                    var binding = binding
                    if binding["HostIp"] == "" { binding["HostIp"] = "0.0.0.0" }
                    return binding
                })
        }
        try validateCreate(config, enginePod: true)
        let labels = config["Labels"]
        guard labels["com.docker.compose.project"].string == project else {
            throw invalid("container does not belong to the selected Compose project")
        }
        let service = labels["com.docker.compose.service"].string
        try checkName(service, limit: 64)
        guard labels["com.docker.compose.container-number"] == "1",
            labels["com.docker.compose.oneoff"].string.lowercased() != "true"
        else {
            throw unsupported("one-off or scaled services in Engine-managed pods")
        }
        try Self.validatePodOptions(config)
        try mergeProcessDefaults(&config, image: imageConfig)
        try mergeHealthcheck(&config, image: imageConfig)
        if config["StopSignal"].string.isEmpty, !imageConfig["StopSignal"].string.isEmpty {
            config["StopSignal"] = imageConfig["StopSignal"]
        }
        try validateStopSettings(config)
        mergeImageConfig(&config, image: imageConfig)
        let workDir = config["WorkingDir"].string
        guard
            workDir.isEmpty
                || (workDir.hasPrefix("/") && !workDir.contains("\0")
                    && FilePath(workDir).lexicallyNormalized().string == workDir)
        else { throw invalid("an Engine-managed pod requires a normalized absolute working directory") }
        guard !config["User"].string.contains("\0") else { throw invalid("invalid pod user") }
        let allTargets = config["Volumes"].object.merging(
            imageConfig["Volumes"].object, uniquingKeysWith: { first, _ in first })
        if !allTargets.isEmpty { config["Volumes"] = .object(allTargets) }
        let host = config["HostConfig"]
        let net = try Self.networking(
            config, service: service, project: project, networks: networks, owners: namespaceOwners)
        let mounts = try Self.mounts(
            config, containerID: containerID, project: project, volumes: volumes, inherited: inheritedAnonymous,
            externalDirectory: externalDirectory)
        // Environment entries with no equals sign explicitly remove an image default.
        let environment = processEnvironmentOverrides(request["Env"].strings, tty: request["Tty"].bool)
            .mapValues { $0.map(JSON.string) ?? .null }
        let policy = host["RestartPolicy"]["Name"].string
        var member: JSON = [
            "name": .string(service), "image": config["Image"], "command": config["Cmd"],
            "entrypoint": config["Entrypoint"],
            "environment": .object(environment), "labels": labels, "restart": .string(policy.isEmpty ? "no" : policy),
            "mounts": .array(mounts.rows), "initProcess": .bool(host["Init"].bool),
            "namespaceOwner": .string(net.owner),
        ]
        if !config["WorkingDir"].string.isEmpty { member["workingDir"] = config["WorkingDir"] }
        if !config["User"].string.isEmpty { member["user"] = config["User"] }
        if !config["StopSignal"].string.isEmpty { member["stopSignal"] = config["StopSignal"] }
        if !host["CapAdd"].strings.isEmpty { member["sysPtrace"] = true }
        if !host["SecurityOpt"].strings.isEmpty { member["seccompUnconfined"] = true }
        if let hash = labels["com.docker.compose.config-hash"].optionalString {
            guard Self.isDigest(hash) else { throw invalid("invalid Compose config hash") }
            member["configHash"] = .string(hash)
        }
        if net.owner == service {
            member["networkAttachments"] = .array(net.attachments)
            var targets = Set<Int>()
            member["ports"] = .array(
                try requestedPortBindings(config).map { p in
                    guard p.proto == "tcp" else { throw unsupported("UDP publication in an Engine-managed pod") }
                    let target = Int(p.key.split(separator: "/")[0])!
                    guard targets.insert(target).inserted else {
                        throw unsupported("multiple publications of the same target in an Engine-managed pod")
                    }
                    return [
                        "target": .integer(Int64(target)), "published": .integer(Int64(p.hostPort)), "protocol": "tcp",
                        "hostIP": .string(p.hostIP),
                    ]
                })
        }
        self.service = service
        self.configuration = config
        self.member = member
        self.networkKeys = net.keys
        self.anonymousVolumeNames = mounts.anonymous
    }

    private static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Sort parent mounts before child mounts (matching Moby's `sortMounts`) with deterministic
    /// tie-breaking by normalized destination path.
    private static func mountOrderKey(_ destination: String) -> (Int, String) {
        (destination.split(separator: "/").count, destination)
    }

    static func validatePodOptions(_ config: JSON) throws {
        // validateCreate validated the Docker field types and recognized options. Reject active
        // stock-only features instead of pretending empty Go wire defaults were explicit requests.
        try checkFields(
            config,
            allowed: [
                "Image", "Cmd", "Entrypoint", "Env", "Labels", "WorkingDir", "User", "AttachStdout", "AttachStderr",
                "ExposedPorts", "Volumes", "HostConfig", "NetworkingConfig", "Healthcheck", "StopSignal", "StopTimeout",
                "ConsoleSize",
            ])
        let host = config["HostConfig"]
        try checkFields(
            host,
            allowed: [
                "Binds", "Mounts", "PortBindings", "NetworkMode", "PublishAllPorts", "LogConfig", "ConsoleSize",
                "Init", "RestartPolicy", "MemorySwappiness", "CapAdd", "SecurityOpt",
            ])
        if !host["LogConfig"]["Config"].isEmpty { throw unsupported("logging options in an Engine-managed pod") }
        guard ["", "no", "unless-stopped"].contains(host["RestartPolicy"]["Name"].string) else {
            throw unsupported("this restart policy in an Engine-managed pod")
        }
        for key in ["MaskedPaths", "ReadonlyPaths"] where host[key] != .null {
            throw unsupported("custom kernel path protections in an Engine-managed pod")
        }
    }

    private static func networking(
        _ config: JSON, service: String, project: String, networks: [String: JSON], owners: [String: String]
    ) throws -> (owner: String, attachments: [JSON], keys: [String: String]) {
        let mode = config["HostConfig"]["NetworkMode"].string
        var endpoints = config["NetworkingConfig"]["EndpointsConfig"].object
        if mode.hasPrefix("container:") {
            let ref = String(mode.dropFirst("container:".count))
            guard let owner = owners[ref], owner != service else {
                throw conflict("shared namespace provider is not an owner in this project")
            }
            try checkName(owner, limit: 64)
            guard endpoints.isEmpty, config["HostConfig"]["PortBindings"].isEmpty,
                !config["HostConfig"]["PublishAllPorts"].bool
            else {
                throw invalid("a namespace-sharing container cannot attach endpoints or publish ports")
            }
            return (owner, [], [:])
        }
        func resolve(_ ref: String) throws -> JSON {
            let matches = networks.values.filter { net in
                let id = net["Id"].optionalString ?? net["ID"].string
                return !ref.isEmpty && (ref == net["Name"].string || ref == id)
            }
            guard matches.count == 1, let net = matches.first,
                net["Labels"]["com.docker.compose.project"] == .string(project),
                !net["Labels"]["com.docker.compose.network"].string.isEmpty
            else { throw missing("project network", ref) }
            return net
        }
        if endpoints.isEmpty, !mode.isEmpty { endpoints[mode] = [:] }
        guard (1...4).contains(endpoints.count) else {
            throw invalid("a pod namespace owner requires one to four project networks")
        }
        var keys = [String: String]()
        var attachments: [JSON] = []
        for (ref, endpoint) in endpoints {
            let network = try resolve(ref)
            let name = network["Name"].string
            let id = network["Id"].optionalString ?? network["ID"].string
            guard endpoint["NetworkID"].string.isEmpty || endpoint["NetworkID"].string == id else {
                throw invalid("endpoint NetworkID does not match the project network")
            }
            guard keys[name] == nil else { throw invalid("duplicate project network attachment") }
            try checkFields(endpoint, allowed: ["Aliases", "NetworkID"])
            keys[name] = network["Labels"]["com.docker.compose.network"].string
            let aliases = Set(
                try endpoint["Aliases"].strings.map { alias in
                    guard let alias = discoveryName(alias) else { throw invalid("invalid network alias") }
                    return alias
                })
            attachments.append(["name": .string(name), "aliases": .strings(aliases.sorted())])
        }
        let primary = try mode.isEmpty ? keys.keys.sorted()[0] : resolve(mode)["Name"].string
        guard keys[primary] != nil else { throw invalid("NetworkMode and attached project networks disagree") }
        attachments.sort { (a, b) in
            let left = a["name"].string
            let right = b["name"].string
            if (left == primary) != (right == primary) { return left == primary }
            return left < right
        }
        return (service, attachments, keys)
    }

    private static func mounts(
        _ config: JSON, containerID: String, project: String, volumes: [String: JSON], inherited: [String: String],
        externalDirectory: (String) throws -> JSON?
    ) throws -> (rows: [JSON], anonymous: [String: String]) {
        let host = config["HostConfig"]
        var requests = host["Mounts"].array
        for bind in host["Binds"].strings {
            let parts = bind.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard (2...3).contains(parts.count) else { throw invalid("expected SOURCE:/absolute/target[:mode]") }
            let mode = parts.count == 3 ? parts[2] : ""
            let options =
                mode.isEmpty ? [] : mode.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            let isBind = parts[0].hasPrefix("/")
            let consistency = options.compactMap(BindConsistency.init(rawValue:))
            guard
                options.allSatisfy({
                    ["ro", "rw"].contains($0) || (BindConsistency(rawValue: $0) != nil && isBind)
                        || ($0 == "nocopy" && !isBind)
                }),
                Set(options).count == options.count, !(options.contains("ro") && options.contains("rw")),
                consistency.count <= 1, consistency.first != .default
            else { throw unsupported("this bind mount mode in an Engine-managed pod") }
            if let consistency = consistency.first { try consistency.validate(type: "bind") }
            var request: JSON = [
                "Type": .string(isBind ? "bind" : "volume"), "Source": .string(parts[0]), "Target": .string(parts[1]),
                "ReadOnly": .bool(options.contains("ro")),
            ]
            if options.contains("nocopy") { request["VolumeOptions"] = ["NoCopy": true] }
            requests.append(request)
        }
        func destination(_ input: String) throws -> String {
            guard input.hasPrefix("/"), !input.contains(where: { ":,\0".contains($0) }),
                !input.split(separator: "/").contains("..")
            else { throw invalid("invalid pod mount destination") }
            let path = FilePath(input).lexicallyNormalized().string
            guard path != "/" else { throw invalid("mount over pod root filesystem") }
            return path
        }
        let explicit = Set(try requests.map { try destination($0["Target"].string) })
        for path in config["Volumes"].object.keys.sorted() where try !explicit.contains(destination(path)) {
            requests.append(["Type": "volume", "Target": .string(path)])
        }
        var targets = Set<String>()
        var attachedVolumes = Set<String>()
        var anonymous: [String: String] = [:]
        var rows: [JSON] = try requests.map { mount in
            let target = try destination(mount["Target"].string)
            guard targets.insert(target).inserted else {
                throw invalid("duplicate mount destination in an Engine-managed pod: \(target)")
            }
            var source = mount["Source"].string
            let type = mount["Type"].string
            var row: JSON = [
                "destination": .string(target), "type": .string(type), "readOnly": .bool(mount["ReadOnly"].bool),
            ]
            switch type {
            case "bind":
                try checkFields(mount, allowed: ["Type", "Target", "Source", "ReadOnly", "Consistency", "BindOptions"])
                try checkFields(mount["BindOptions"], allowed: ["CreateMountpoint"])
                try validateTypes(mount["BindOptions"], bools: ["CreateMountpoint"])
                // validateCreate already checks the structured consistency and its type.
                var directory: ObjCBool = false
                guard source.hasPrefix("/"), !source.contains("\0"),
                    FileManager.default.fileExists(atPath: source, isDirectory: &directory), directory.boolValue
                else {
                    throw invalid("an Engine-managed pod bind requires an existing host directory")
                }
            case "volume":
                try checkFields(mount, allowed: ["Type", "Target", "Source", "ReadOnly", "VolumeOptions"])
                try checkFields(mount["VolumeOptions"], allowed: ["NoCopy"])
                try validateTypes(mount["VolumeOptions"], bools: ["NoCopy"])
                if source.isEmpty || inherited[target] == source {
                    let generated = SHA256.hash(data: Data((containerID + "\0" + target).utf8)).map {
                        String(format: "%02x", $0)
                    }.joined()
                    source = inherited[target] ?? generated
                    guard isDigest(source) else { throw invalid("invalid inherited anonymous volume name") }
                    if volumes[source]?["DockAirDeleting"] == true {
                        throw conflict("anonymous project volume is being removed")
                    }
                    if source != inherited[target], volumes[source] != nil {
                        throw conflict("anonymous volume name is already reserved")
                    }
                    anonymous[target] = source
                } else if volumes[source] == nil, let identity = try externalDirectory(source) {
                    row["externalDirectory"] = identity
                } else {
                    guard let receipt = volumes[source], receipt["Name"] == .string(source),
                        receipt["Labels"]["com.docker.compose.project"] == .string(project),
                        !receipt["Labels"]["com.docker.compose.volume"].string.isEmpty
                    else { throw missing("project volume", source) }
                    guard receipt["DockAirDeleting"] != true else { throw conflict("project volume is being removed") }
                }
                if mount["VolumeOptions"]["NoCopy"].bool { row["noCopy"] = true }
                guard row["externalDirectory"] != .null || attachedVolumes.insert(source).inserted else {
                    throw unsupported("attaching the same pod volume at multiple destinations")
                }
            default: throw unsupported("mount type in an Engine-managed pod")
            }
            row["source"] = .string(source)
            return row
        }
        rows.sort { Self.mountOrderKey($0["destination"].string) < Self.mountOrderKey($1["destination"].string) }
        return (rows, anonymous)
    }
}
