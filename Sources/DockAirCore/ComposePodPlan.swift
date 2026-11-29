import Foundation

func validateComposePodServiceOptions(_ service: JSON, name: String) throws {
    for key in ["stdin_open", "tty", "hostname", "group_add", "dns", "dns_search", "dns_opt", "post_start", "pre_stop"]
    where !service[key].isEmpty {
        throw unsupported("Compose pod service \(name) option \(key)")
    }
}

/// The service processes, mounts and networking to boot from Docker Compose's active model.
public struct ComposePodPlan: Sendable {
    public let name: String
    public let configuration: JSON

    public static func validateProjectName(_ name: String) throws {
        guard !name.isEmpty, name.utf8.count <= 64, name.first?.isASCII == true,
            name.first?.isLetter == true || name.first?.isNumber == true,
            name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 })
        else {
            throw invalid(
                "invalid Compose pod project name; use 1–64 lowercase letters, digits, underscores or hyphens")
        }
    }

    public init(config: Data, cpus: Int, memoryMiB: Int, projectNetworking: Bool = false) throws {
        let project = try ComposeProject.model(config)
        try composeFields(
            project, ["name", "services", "networks", "volumes"], at: "pod project", allowExtensions: true)
        try validateTypes(project, strings: ["name"], maps: ["networks", "volumes", "services"])
        let name = project["name"].string
        try Self.validateProjectName(name)
        guard cpus > 0, cpus <= ProcessInfo.processInfo.processorCount else {
            throw invalid("pod CPU count must be positive and fit the host's logical CPU count")
        }
        guard memoryMiB >= 256, UInt64(memoryMiB) <= ProcessInfo.processInfo.physicalMemory >> 20 else {
            throw invalid("pod memory must be at least 256 MiB and fit the host's physical memory")
        }
        let services = project["services"].object
        let networking = projectNetworking ? try ComposePodProjectNetworking(project) : nil
        let serviceOrder = try networking?.serviceOrder ?? Self.loopbackPair(project)
        var serviceFields: Set<String> = [
            "image", "build", "platform", "network_mode", "networks", "depends_on", "profiles", "entrypoint",
            "command", "environment", "user", "working_dir", "restart", "volumes", "labels", "stdin_open", "tty",
            "hostname", "group_add", "dns", "dns_search", "dns_opt", "post_start", "pre_stop",
        ]
        if projectNetworking { serviceFields.formUnion(["init", "ports"]) }
        var volumes: [String: String] = [:]
        for (key, spec) in project["volumes"].object {
            try composeFields(spec, ["name", "driver", "external"], at: "pod volume \(key)")
            guard !spec["external"].bool, spec["name"] == .string(name + "_" + key),
                spec["driver"] == .null || spec["driver"] == "local"
            else { throw invalid("pod volume \(key) must be local and project-owned with its default name") }
            try checkName(spec["name"].string, limit: enginePodVolumeNameLimit)
            volumes[key] = spec["name"].string
        }
        var owners: [String: String] = [:]
        var members: [JSON] = []
        for key in serviceOrder {
            try checkName(key, limit: 64)
            let service = services[key]!
            try composeFields(service, serviceFields, at: "pod service \(key)", allowExtensions: true)
            try validateTypes(
                service, strings: ["image", "network_mode", "platform", "user", "working_dir", "restart", "hostname"],
                bools: ["stdin_open", "tty"], arrays: ["volumes", "post_start", "pre_stop"],
                maps: ["networks", "depends_on", "environment", "build", "labels"],
                stringArrays: ["entrypoint", "command", "profiles", "dns", "dns_search", "dns_opt", "group_add"])
            try validateComposePodServiceOptions(service, name: key)
            guard [JSON.null, "linux/arm64", "linux/arm64/v8"].contains(service["platform"]) else {
                throw invalid("pod service \(key) requires a locally cached linux/arm64 image")
            }
            let restart = service["restart"].optionalString ?? "no"
            guard ["no", "unless-stopped"].contains(restart) else {
                throw invalid("pod service \(key) supports restart policies no and unless-stopped")
            }
            let reference = service["image"].optionalString ?? (service["build"] == .null ? "" : name + "-" + key)
            try checkReference(reference)
            let env = service["environment"].object
            for (variable, value) in env {
                guard !variable.isEmpty, !variable.contains("="), !variable.contains("\0"),
                    value == .null || (value.optionalString != nil && !value.string.contains("\0"))
                else { throw invalid("invalid environment entry in pod service \(key)") }
            }
            guard (service["entrypoint"].strings + service["command"].strings).allSatisfy({ !$0.contains("\0") }),
                !service["user"].string.contains("\0")
            else {
                throw invalid("pod command, entrypoint and user cannot contain NUL")
            }
            try validateEnvironment([], workingDirectory: service["working_dir"].string)
            var member: JSON = [
                "name": .string(key), "image": .string(reference), "command": service["command"],
                "entrypoint": service["entrypoint"], "environment": .object(env), "restart": .string(restart),
            ]
            if service["labels"] != .null {
                guard service["labels"].object.allSatisfy({ !$0.key.isEmpty && $0.value.optionalString != nil }) else {
                    throw invalid("pod service labels must contain string keys and values")
                }
                member["labels"] = service["labels"]
            }
            if service["working_dir"] != .null { member["workingDir"] = service["working_dir"] }
            if service["user"] != .null { member["user"] = service["user"] }
            var mounts: [JSON] = []
            var destinations: Set<String> = []
            for mount in service["volumes"].array {
                let translated = try Self.mount(mount, service: key, volumes: volumes)
                guard destinations.insert(translated["destination"].string).inserted else {
                    throw invalid("duplicate pod mount destination in \(key)")
                }
                if translated["type"] == "volume" {
                    let source = translated["source"].string
                    if let previous = owners[source] {
                        throw invalid("pod volume \(source) must have one mount; used by \(previous) and \(key)")
                    }
                    owners[source] = key
                }
                mounts.append(translated)
            }
            member["mounts"] = .array(mounts)
            for (field, value) in networking?.members[key]?.object ?? [:] { member[field] = value }
            members.append(member)
        }
        self.name = name
        var plan: JSON = [
            "id": .string(name), "cpus": .integer(Int64(cpus)), "memoryMiB": .integer(Int64(memoryMiB)),
            "members": .array(members),
        ]
        if let networking {
            plan["projectNetworks"] = .strings(networking.networkKeys.keys.sorted())
            plan["projectNetworkKeys"] = .strings(networking.networkKeys)
        }
        configuration = plan
    }

    private static func loopbackPair(_ project: JSON) throws -> [String] {
        let services = project["services"].object
        let name = project["name"].string
        guard services.count == 2 else {
            throw invalid("compose pod up requires two active services; check --profile and network_mode: service:NAME")
        }
        let followers = services.filter { $0.value["network_mode"].string.hasPrefix("service:") }
        guard followers.count == 1, let follower = followers.first else {
            throw invalid("compose pod up requires exactly one service with network_mode: service:NAME")
        }
        let provider = String(follower.value["network_mode"].string.dropFirst("service:".count))
        guard provider != follower.key, services[provider] != nil else {
            throw invalid("pod service \(follower.key) must join the other active service's network namespace")
        }
        for (key, network) in project["networks"].object {
            guard key == "default" else {
                throw invalid("pod networking supports the project default only; found \(key)")
            }
            try composeFields(network, ["name", "ipam", "external"], at: "pod network default")
            guard network["name"] == .string(name + "_default"),
                network["ipam"] == .null || network["ipam"] == [:], !network["external"].bool
            else {
                throw invalid("compose pod up requires the implicit project network; its only interface is loopback")
            }
        }
        let order = [provider, follower.key]
        for key in order {
            let service = services[key]!
            if key == provider {
                guard service["network_mode"] == .null || service["network_mode"] == "none",
                    service["networks"].object.allSatisfy({
                        $0.key == "default" && ($0.value == .null || $0.value == [:])
                    })
                else {
                    throw invalid(
                        "pod namespace provider \(key) supports only loopback on the implicit project network or network_mode: none"
                    )
                }
            } else if !service["networks"].object.isEmpty {
                throw invalid("pod service \(key) joins \(provider) and cannot attach additional networks")
            }
            for (dependency, rule) in service["depends_on"].object {
                try composeFields(
                    rule, ["condition", "required", "restart"], at: "pod dependency \(key).\(dependency)")
                guard key != provider, dependency == provider, rule["condition"] == "service_started",
                    rule["required"] != false
                else {
                    throw invalid("compose pod up supports only a required service_started dependency on \(provider)")
                }
            }
        }
        return order
    }

    private static func mount(_ spec: JSON, service: String, volumes: [String: String]) throws -> JSON {
        let kind = spec["type"].string
        try composeFields(
            spec, ["type", "source", "target", "read_only", "consistency", kind], at: "pod mount in \(service)")
        try validateTypes(spec, strings: ["source", "target", "type", "consistency"], bools: ["read_only"])
        let destination = spec["target"].string
        guard destination.hasPrefix("/"), destination != "/", !destination.contains("\0"),
            destination.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." })
        else { throw invalid("pod mount in \(service) needs an absolute guest destination other than /") }
        var result: JSON = [
            "type": .string(kind), "readOnly": .bool(spec["read_only"].bool), "destination": .string(destination),
        ]
        let source = spec["source"].string
        let consistency = spec["consistency"].string
        if !consistency.isEmpty {
            guard let mode = BindConsistency(rawValue: consistency) else {
                throw unsupported("mount consistency \(consistency) for \(kind)")
            }
            try mode.validate(type: kind)
        }
        switch kind {
        case "volume":
            guard let physicalName = volumes[source] else {
                throw invalid("pod mount \(destination) requires a declared project-owned named volume")
            }
            if spec["volume"] != .null { try composeFields(spec["volume"], ["nocopy"], at: "pod volume mount") }
            result["source"] = .string(physicalName)
            if spec["volume"]["nocopy"].bool { result["noCopy"] = true }
        case "bind":
            if spec["bind"] != .null {
                try composeFields(spec["bind"], ["create_host_path"], at: "pod bind mount")
            }
            var directory: ObjCBool = false
            guard source.hasPrefix("/"), !source.contains("\0"),
                FileManager.default.fileExists(atPath: source, isDirectory: &directory), directory.boolValue
            else {
                throw invalid("pod bind source for \(service) at \(destination) must be an existing host directory")
            }
            result["source"] = .string(source)
        default: throw invalid("pod mount \(destination) supports existing directory binds and project-owned volumes")
        }
        return result
    }
}
