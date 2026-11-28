import Foundation

/// Resolves logical Compose network keys to the names and DNS aliases used by the namespace owners.
struct ComposePodProjectNetworking {
    let networkKeys: [String: String]
    let serviceOrder: [String]
    let members: [String: JSON]

    init(_ project: JSON) throws {
        let services = project["services"].object
        guard !services.isEmpty else { throw invalid("compose pod up requires at least one active service") }
        guard services.count <= 32 else { throw invalid("project-networked pods support up to 32 active services") }
        let declarations = try composeResourceNames(project["networks"], network: true)
        for (key, definition) in project["networks"].object {
            try composeFields(definition, ["name", "driver", "external", "internal", "ipam"], at: "pod network \(key)")
            guard definition["name"].string.lowercased() != "dockair-default" else {
                throw invalid("pod network \(key) uses the reserved Docker bridge ID dockair-default")
            }
            guard !definition["external"].bool, !definition["internal"].bool else {
                throw invalid("pod network \(key) must be a project-owned bridge without internal isolation")
            }
        }
        var settings: [String: JSON] = [:]
        var dependencies: [String: Set<String>] = [:]
        var followers = Set<String>()
        var hostBindings: [Int64: Set<String>] = [:]
        for (key, service) in services {
            try validateTypes(
                service, strings: ["network_mode"], bools: ["init"], arrays: ["ports"],
                maps: ["networks", "depends_on"])
            var member: JSON = ["initProcess": .bool(service["init"].bool)]
            var required = Set<String>()
            if let mode = service["network_mode"].optionalString {
                guard mode.hasPrefix("service:") else {
                    throw invalid("project-networked pod service \(key) supports only network_mode: service:NAME")
                }
                let owner = String(mode.dropFirst("service:".count))
                guard key != owner, let provider = services[owner], provider["network_mode"] == .null else {
                    throw invalid("pod service \(key) must join an active service that owns its network namespace")
                }
                guard service["networks"].object.isEmpty, service["ports"].array.isEmpty else {
                    throw invalid("pod service \(key) joins \(owner) and cannot attach networks or publish ports")
                }
                member["namespaceOwner"] = .string(owner)
                required.insert(owner)
                followers.insert(key)
            } else {
                member["namespaceOwner"] = .string(key)
                member["networkAttachments"] = try Self.attachments(
                    service["networks"], service: key, project: project["name"].string, declarations: declarations)
                let ports = try Self.ports(service)
                for port in ports where port["published"].int != 0 {
                    let number = port["published"].int
                    let address = port["hostIP"].string
                    let bound = hostBindings[number, default: []]
                    guard !bound.contains(address), !bound.contains("0.0.0.0"), address != "0.0.0.0" || bound.isEmpty
                    else { throw invalid("pod services have overlapping host TCP bindings on port \(number)") }
                    hostBindings[number, default: []].insert(address)
                }
                member["ports"] = .array(ports)
            }
            for (dependency, rule) in service["depends_on"].object {
                try composeFields(
                    rule, ["condition", "required", "restart"], at: "pod dependency \(key).\(dependency)")
                try validateTypes(rule, strings: ["condition"], bools: ["required", "restart"])
                guard services[dependency] != nil, rule["condition"] == "service_started", rule["required"] != false
                else { throw invalid("pod service \(key) supports only required service_started dependencies") }
                // Compose itself adds restart: true to the namespace-sharing dependency.
                guard !rule["restart"].bool || member["namespaceOwner"] == .string(dependency) else {
                    throw invalid("pod service \(key) cannot propagate an explicit dependency restart")
                }
                required.insert(dependency)
            }
            dependencies[key] = required
            settings[key] = member
        }
        var ordered: [String] = []
        while !dependencies.isEmpty {
            let ready = dependencies.filter { $0.value.isDisjoint(with: dependencies.keys) }.keys
            guard let next = ready.filter({ !followers.contains($0) }).min() ?? ready.min() else {
                throw invalid("Compose pod dependency cycle involving \(dependencies.keys.sorted())")
            }
            ordered.append(next)
            dependencies.removeValue(forKey: next)
        }
        networkKeys = Dictionary(uniqueKeysWithValues: declarations.map { ($0.value, $0.key) })
        serviceOrder = ordered
        members = settings
    }

    private static func attachments(_ value: JSON, service: String, project: String, declarations: [String: String])
        throws -> JSON
    {
        guard (1...4).contains(value.object.count) else {
            throw invalid("pod namespace owner \(service) needs between one and four declared project networks")
        }
        var attachments: [JSON] = []
        for (key, spec) in value.object {
            guard let actual = declarations[key] else { throw invalid("undeclared Compose pod network \(key)") }
            if spec != .null {
                try composeFields(spec, ["aliases"], at: "pod service \(service) network \(key)")
                try validateTypes(spec, stringArrays: ["aliases"])
            }
            let aliases = try ([service, "\(project)-\(service)-1"] + spec["aliases"].strings).map { alias in
                guard let dns = discoveryName(alias) else { throw invalid("invalid pod network DNS alias \(alias)") }
                return dns
            }
            let unique = Set(aliases)
            guard unique.count <= 128 else { throw invalid("a pod endpoint supports up to 128 unique DNS aliases") }
            attachments.append(["name": .string(actual), "aliases": .strings(unique.sorted())])
        }
        return .array(attachments.sorted { $0["name"].string < $1["name"].string })
    }

    private static func ports(_ service: JSON) throws -> [JSON] {
        var body: JSON = [:]
        var host: JSON = [:]
        _ = try composePorts(service, body: &body, host: &host)
        body["HostConfig"] = host
        var targets = Set<Int64>()
        return try requestedPortBindings(body).map { binding in
            guard binding.proto == "tcp" else { throw invalid("project-networked pods publish only TCP ports") }
            let target = Int64(binding.key.split(separator: "/")[0])!
            guard targets.insert(target).inserted else {
                throw invalid("a pod service can publish each target TCP port only once")
            }
            return [
                "target": .integer(target), "published": .integer(Int64(binding.hostPort)), "protocol": "tcp",
                "hostIP": .string(binding.hostIP),
            ]
        }
    }
}
