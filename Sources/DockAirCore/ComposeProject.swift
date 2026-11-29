import ContainerAPIClient
import Foundation

/// Executable portion of the canonical project emitted by Docker Compose's config --format json.
public struct ComposeProject: Sendable {
    public let name: String
    public let usesEnginePod: Bool
    public let networks: [String: String]
    public let volumes: [String: String]
    let networkLabels: [String: [String: String]]
    let volumeLabels: [String: [String: String]]
    let externalNetworks: Set<String>
    let internalNetworks: Set<String>
    let externalVolumes: Set<String>
    let volumeOptions: [String: ComposeVolumeOptions]
    let sharedVolumeKeys: Set<String>
    /// Dependencies precede their dependents. Independent services have deterministic ordering.
    public let services: [ComposeService]
    private(set) var declaredServiceNames: Set<String>
    private let platformScope: ComposePlatformScope
    /// Referenced build recipes outside the selected runtime services. These services never start implicitly.
    private(set) var buildProviders: [ComposeService] = []

    public var needsBuildProviders: Bool {
        !Set(services.flatMap { $0.build?.serviceContexts ?? [] }).isSubset(of: Set(services.map(\.name)))
    }

    /// Keep inactive profile services during orphan cleanup without translating their runtime options.
    public mutating func includeDeclaredServiceNames(from data: Data) throws {
        let all = try Self.model(data)
        guard all["name"] == .string(name), case .object(let services) = all["services"],
            declaredServiceNames.isSubset(of: services.keys)
        else { throw conflict("Compose project changed while resolving declared services") }
        declaredServiceNames = Set(services.keys)
    }

    public mutating func includeBuildProviders(from data: Data) throws {
        let runtime = Set(services.map(\.name))
        let missing = Set(services.flatMap { $0.build?.serviceContexts ?? [] }).subtracting(runtime)
        guard !missing.isEmpty else { return }
        let providers = try Self.projectedBuild(config: data, selected: missing, platformScope: platformScope)
        guard providers.name == name else { throw conflict("Compose project changed while resolving build contexts") }
        buildProviders = providers.services.filter { !runtime.contains($0.name) }
    }

    /// With no selection the input is Compose's active-profile view. Profiled BuildKit
    /// providers outside it can be added from the all-profile view without selecting other roots.
    /// Named builds receive that all-profile view up front and follow only their build edges.
    public static func buildProject(config: Data) throws -> Self {
        try projectedBuild(config: config, selected: nil)
    }

    public static func buildProject(config: Data, names: Set<String>) throws -> Self {
        try projectedBuild(config: config, selected: names)
    }

    private static func projectedBuild(
        config: Data, selected names: Set<String>?, platformScope: ComposePlatformScope = .build
    )
        throws -> Self
    {
        let model = try Self.model(config)
        var services: [String: JSON] = [:]
        var pending = Array(names ?? Set(model["services"].object.filter { $0.value["build"] != .null }.keys))
        while let name = pending.popLast() {
            guard services[name] == nil else { continue }
            guard let definition = model["services"].object[name] else { throw invalid("no such service: \(name)") }
            var recipe = definition.object.filter { ["image", "build", "platform"].contains($0.key) }
            recipe["network_mode"] = "none"
            services[name] = .object(recipe)
            if names != nil {
                for source in definition["build"]["additional_contexts"].stringMap.values
                where source.hasPrefix("service:") {
                    pending.append(String(source.dropFirst(8)))
                }
            }
        }
        let secrets = Set(services.values.flatMap { $0["build"]["secrets"].array }.map { $0["source"].string })
        let project: JSON = [
            "name": model["name"], "services": .object(services),
            "secrets": .object(model["secrets"].object.filter { secrets.contains($0.key) }),
        ]
        return try Self(project: project, allowEmpty: names == nil, platformScope: platformScope)
    }

    public init(
        config: Data, loadWatchIgnores: Bool = false, volumeUsageConfigs: [Data] = [],
        scaleOverrides: [String: Int] = [:], serviceWithoutDependencies: String? = nil, enginePodProject: String? = nil,
        allowEmpty: Bool = false
    ) throws {
        try self.init(
            project: Self.model(config), loadWatchIgnores: loadWatchIgnores, volumeUsageConfigs: volumeUsageConfigs,
            scaleOverrides: scaleOverrides, serviceWithoutDependencies: serviceWithoutDependencies,
            allowEmpty: allowEmpty,
            enginePodProject: enginePodProject)
    }

    private init(
        project: JSON, loadWatchIgnores: Bool = false, volumeUsageConfigs: [Data] = [],
        scaleOverrides: [String: Int] = [:], serviceWithoutDependencies: String? = nil, allowEmpty: Bool = false,
        platformScope: ComposePlatformScope = .runtime, enginePodProject: String? = nil
    ) throws {
        self.platformScope = platformScope
        try composeFields(
            project, ["name", "services", "networks", "volumes", "configs", "secrets"], at: "project",
            allowExtensions: true)
        try validateTypes(project, maps: ["services", "networks", "volumes", "configs", "secrets"])
        let files = try ComposeFileResources(project)
        name = project["name"].string
        declaredServiceNames = Set(project["services"].object.keys)
        usesEnginePod = enginePodProject == name
        try checkName(name, limit: nil)
        networks = try composeResourceNames(project["networks"], network: true)
        volumes = try composeResourceNames(project["volumes"], network: false)
        networkLabels = try project["networks"].object.mapValues { try composeLabels($0["labels"]) }
        volumeLabels = try project["volumes"].object.mapValues { try composeLabels($0["labels"], volume: true) }
        externalNetworks = Set(
            project["networks"].object.values.filter { $0["external"].bool }.map { $0["name"].string })
        internalNetworks = Set(
            project["networks"].object.values.filter { $0["internal"].bool }.map { $0["name"].string })
        externalVolumes = Set(project["volumes"].object.values.filter { $0["external"].bool }.map { $0["name"].string })
        volumeOptions = try project["volumes"].object.mapValues { try ComposeVolumeOptions($0["driver_opts"]) }
        let declarations = try Self.serviceDeclarations(project, activeModels: volumeUsageConfigs.map(Self.model))
        var definitions = project["services"].object
        if let serviceWithoutDependencies {
            guard var target = definitions[serviceWithoutDependencies] else {
                throw invalid("unknown Compose service \(serviceWithoutDependencies)")
            }
            // Volume sharing uses the original dependency graph. --no-deps limits only execution.
            target["depends_on"] = [:]
            definitions = [serviceWithoutDependencies: target]
        }
        guard allowEmpty || !definitions.isEmpty else { throw invalid("the Compose project has no services") }
        if let unknown = scaleOverrides.keys.sorted().first(where: { definitions[$0] == nil }) {
            throw invalid("cannot scale unknown or unselected Compose service \(unknown)")
        }
        sharedVolumeKeys = try Self.sharedVolumes(project, services: declarations, overrides: scaleOverrides)
        try Self.checkReplicaNames(
            project: name, selected: definitions, services: declarations, overrides: scaleOverrides)
        try checkComposeNames(definitions.keys, kind: "service")
        var pending: [String: ComposeService] = [:]
        for (name, value) in definitions {
            let links = try composeLinks(
                name, value, project: self.name, services: declarations, overrides: scaleOverrides)
            let service = try ComposeService(
                name, value, project: self.name, networks: networks, volumes: volumes, files: files,
                loadWatchIgnores: loadWatchIgnores, scaleOverride: scaleOverrides[name], platformScope: platformScope,
                usesEnginePod: usesEnginePod, links: links, includeLinkDependencies: serviceWithoutDependencies == nil)
            for (dependency, edge) in service.dependencyRules where edge.required && definitions[dependency] == nil {
                throw invalid("service \(name) depends on missing service \(dependency)")
            }
            pending[name] = service
        }
        try checkComposeNames(
            pending.values.flatMap { [$0.containerName, $0.containerName + "-next"] },
            kind: "container or replacement")
        var ordered: [ComposeService] = []
        while !pending.isEmpty {
            let ready = pending.values.filter { service in
                service.dependencyRules.keys.allSatisfy { pending[$0] == nil }
            }
            .sorted { $0.name < $1.name }
            guard !ready.isEmpty else { throw invalid("Compose dependency cycle involving \(pending.keys.sorted())") }
            ordered += ready
            for service in ready { pending.removeValue(forKey: service.name) }
        }
        services = ordered
    }

    static func model(_ config: Data) throws -> JSON {
        // Compose doubles literal dollars so its serialized output can be interpolated again.
        if config.contains(0x24), let text = String(data: config, encoding: .utf8) {
            return try JSON.decode(Data(text.replacingOccurrences(of: "$$", with: "$", options: .literal).utf8))
        }
        return try JSON.decode(config)
    }

    /// Validate generated replica names against named services without expanding replica counts.
    private static func checkReplicaNames(
        project: String, selected: [String: JSON], services: [String: JSON], overrides: [String: Int]
    ) throws {
        let byName = Dictionary(services.keys.map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let prefix = project.lowercased() + "-"
        for (name, definition) in services {
            guard let literal = definition["container_name"].optionalString else { continue }
            let custom = literal.lowercased()
            guard custom.hasPrefix(prefix) else { continue }
            var suffix = custom.dropFirst(prefix.count)
            if suffix.hasSuffix("-next") { suffix = suffix.dropLast(5) }
            guard let dash = suffix.lastIndex(of: "-") else { continue }
            let digits = suffix.suffix(from: suffix.index(after: dash))
            guard let index = Int(digits), index > 0, String(index) == digits,
                let other = byName[String(suffix[..<dash])], let service = services[other],
                service["container_name"] == .null,
                selected[name] != nil || selected[other] != nil,
                try index <= replicaCount(other, service, overriding: overrides[other])
            else { continue }
            throw invalid("custom container name \(literal) conflicts with replica \(index) of \(other)")
        }
    }

    private static func serviceDeclarations(_ project: JSON, activeModels: [JSON]) throws -> [String: JSON] {
        let volumes = project["volumes"].object
        let selected = project["services"].object
        var services = selected
        for active in activeModels {
            guard active["name"] == project["name"] else {
                throw conflict("Compose project changed while reading volume usage")
            }
            for (key, definition) in volumes
            where active["volumes"][key] != .null && active["volumes"][key] != definition {
                throw conflict("Compose volume \(key) changed while reading volume usage")
            }
            for (name, value) in active["services"].object {
                if let original = services[name],
                    original["container_name"] != value["container_name"] || original["volumes"] != value["volumes"]
                        || original["links"] != value["links"]
                        || requiredDependencies(original) != requiredDependencies(value)
                        || original["scale"] != value["scale"]
                        || original["deploy"]["replicas"] != value["deploy"]["replicas"]
                {
                    throw conflict("Compose service \(name) changed while reading volume usage")
                }
                services[name] = value
            }
        }
        return services
    }

    private static func requiredDependencies(_ service: JSON) -> [String: JSON] {
        service["depends_on"].object.filter { $0.value["required"] != false }
    }

    /// Count concurrent service instances. Multiple mount paths in one instance share one VM.
    private static func sharedVolumes(_ project: JSON, services: [String: JSON], overrides: [String: Int]) throws
        -> Set<String>
    {
        let volumes = project["volumes"].object
        guard !volumes.isEmpty else { return [] }
        var consumers: [String: Set<String>] = [:]
        var shared = Set<String>()
        for (name, service) in services {
            let count = try replicaCount(name, service, overriding: overrides[name])
            guard count > 0 else { continue }
            for mount in service["volumes"].array where mount["type"].string == "volume" {
                let key = mount["source"].string
                if let volume = volumes[key], !volume["external"].bool, volume["driver_opts"].object.isEmpty {
                    consumers[key, default: []].insert(name)
                    if count > 1 { shared.insert(key) }
                }
            }
        }
        func completedBefore(_ service: String) -> Set<String> {
            var pending = [service]
            var visited = Set<String>()
            var completed = Set<String>()
            while let name = pending.popLast() {
                guard visited.insert(name).inserted, let definition = services[name] else { continue }
                for (dependency, edge) in requiredDependencies(definition) {
                    if edge["condition"].string == "service_completed_successfully" { completed.insert(dependency) }
                    pending.append(dependency)
                }
            }
            return completed
        }
        var predecessors: [String: Set<String>] = [:]
        for (key, names) in consumers where names.count > 1 && !shared.contains(key) {
            for name in names where predecessors[name] == nil { predecessors[name] = completedBefore(name) }
            if names.contains(where: { name in
                names.contains { other in
                    name != other && predecessors[name]?.contains(other) == false
                        && predecessors[other]?.contains(name) == false
                }
            }) {
                shared.insert(key)
            }
        }
        return shared
    }
}

private func checkComposeNames(_ names: some Collection<String>, kind: String) throws {
    guard Set(names.map { $0.lowercased() }).count == names.count else {
        throw invalid("duplicate case-insensitive Compose \(kind) names")
    }
}

func replicaCount(_ name: String, _ service: JSON, overriding override: Int?) throws -> Int {
    let scale = service["scale"]
    let deploy = service["deploy"]["replicas"]
    for value in [scale, deploy] where value != .null {
        guard case .integer(let count) = value, count >= 0, Int(exactly: count) != nil else {
            throw invalid("service \(name) requires a nonnegative integer replica count")
        }
    }
    guard scale == .null || deploy == .null || scale == deploy else {
        throw invalid("service \(name) declares different scale and deploy.replicas counts")
    }
    let count = override ?? (scale != .null ? Int(scale.int) : deploy != .null ? Int(deploy.int) : 1)
    guard count >= 0 else { throw invalid("service \(name) requires a nonnegative replica count") }
    return count
}

func composeResourceNames(_ definitions: JSON, network: Bool) throws -> [String: String] {
    let kind = network ? "network" : "volume"
    try checkComposeNames(definitions.object.keys, kind: kind)
    var names: [String: String] = [:]
    for (key, resource) in definitions.object {
        try checkName(key, limit: nil)
        try composeFields(
            resource,
            network
                ? ["name", "driver", "external", "internal", "ipam", "labels"]
                : ["name", "driver", "external", "driver_opts", "labels"],
            at: "\(kind) \(key)")
        try validateTypes(
            resource, strings: ["name", "driver"], bools: ["external", "internal"], maps: ["ipam"],
            stringMaps: ["driver_opts"])
        if resource["external"].bool,
            resource["driver"] != .null || resource["labels"] != .null
                || !resource["driver_opts"].object.isEmpty || !resource["ipam"].object.isEmpty
        {
            throw invalid("external Compose \(kind) \(key) cannot define resource creation options")
        }
        guard ["", network ? "bridge" : "local"].contains(resource["driver"].string),
            resource["ipam"].object.isEmpty
        else { throw unsupported("custom Compose resource drivers or IPAM") }
        let name = resource["name"].string
        try checkName(name, limit: network ? 63 : volumeNameLimit)
        if network && ["bridge", "default", "none", "host"].contains(name.lowercased()) {
            throw invalid("the Compose network name must identify a project network")
        }
        names[key] = name
    }
    try checkComposeNames(names.values, kind: kind)
    return names
}

struct ComposeVolumeOptions: Sendable {
    let raw: JSON
    let identity: String

    init(_ options: JSON) throws {
        raw = options == .null ? [:] : options
        // Compare capacities in bytes so equivalent spellings (1G, 1024M) reuse the same volume.
        let size = try linuxVolumeSize(raw)
        if let device = raw["device"].optionalString {
            identity = "bind:" + device
        } else {
            identity = size.map { "ext4:\($0)" } ?? raw["type"].string
        }
    }
}

enum ComposeDependencyCondition: String, Sendable, Hashable {
    case started = "service_started"
    case healthy = "service_healthy"
    case completed = "service_completed_successfully"
}

struct ComposeDependency: Sendable {
    let condition: ComposeDependencyCondition
    let required: Bool
    let restart: Bool
}

public struct ComposeService: Sendable {
    public let name: String
    public let containerName: String
    public let replicas: Int
    public let hasCustomContainerName: Bool
    public let image: String
    public let build: ComposeBuild?
    public let watch: [ComposeWatchRule]
    let postStart: [ComposeLifecycleHook]
    let preStop: [ComposeLifecycleHook]
    let labelFiles: [String]
    public var hasPostStartHooks: Bool { !postStart.isEmpty }
    public let hasExplicitImage: Bool
    public let platform: String
    public let pullPolicy: ComposePullPolicy
    let fileGrants: [ComposeFileGrant]
    let explicitlyExposedPorts: [String: JSON]
    let dependencyRules: [String: ComposeDependency]
    let namespaceOwner: String?
    private let links: [ComposeServiceLink]
    private let projectName: String
    public var dependencies: [String: String] { dependencyRules.mapValues { $0.condition.rawValue } }
    /// Docker Engine create request, before adding executor-owned lifecycle labels.
    public let config: JSON

    func containerConfig(index: Int) -> JSON {
        var body = config
        if index != 1, !links.isEmpty { applyComposeLinks(links, project: projectName, index: index, config: &body) }
        // Compose keeps stdin open independently of attaching it during service creation.
        body["OpenStdin"] = .bool(config["OpenStdin"].bool)
        body["Tty"] = .bool(config["Tty"].bool)
        body["AttachStdin"] = false
        body["StdinOnce"] = false
        body["AttachStdout"] = true
        body["AttachStderr"] = true
        return body
    }

    public func instanceName(_ index: Int) -> String {
        if hasCustomContainerName || index == 1 { return containerName }
        return containerName.dropLast() + String(index)
    }

    /// Check only when creating the desired instances. A service previously started with
    /// a lower count can still be inspected or removed with the original declaration.
    func validateReplicaPlacement(count: Int? = nil) throws {
        let count = count ?? replicas
        if count > 1, try requestedPortBindings(config).contains(where: { $0.hostPort != 0 }) {
            throw invalid("service \(name) cannot use a fixed published host port with \(count) replicas")
        }
    }

    fileprivate init(
        _ name: String, _ service: JSON, project: String, networks: [String: String], volumes: [String: String],
        files: ComposeFileResources, loadWatchIgnores: Bool, scaleOverride: Int?, platformScope: ComposePlatformScope,
        usesEnginePod: Bool, links: [ComposeServiceLink], includeLinkDependencies: Bool
    ) throws {
        self.links = links
        projectName = project
        try checkName(name, limit: nil)
        try composeFields(
            service,
            Set([
                "image", "command", "entrypoint", "networks", "depends_on", "healthcheck", "cpus", "mem_limit",
                "environment", "user", "working_dir", "pull_policy", "restart", "volumes", "network_mode", "ports",
                "expose", "build", "platform", "develop", "profiles", "container_name", "secrets", "configs", "scale",
                "deploy", "labels", "mac_address", "extra_hosts", "read_only", "tmpfs", "shm_size", "cap_add",
                "cap_drop", "stop_signal", "stop_grace_period", "init", "ulimits", "links", "stdin_open", "tty",
                "hostname", "group_add", "dns", "dns_search", "dns_opt", "post_start", "pre_stop", "label_file",
                "security_opt",
                // Engine settings and client features decided in composeEngineSettings.
                "annotations", "attach", "blkio_config", "cgroup", "cgroup_parent", "cpu_count", "cpu_percent",
                "cpu_period", "cpu_quota", "cpu_rt_period", "cpu_rt_runtime", "cpu_shares", "cpuset",
                "credential_spec", "device_cgroup_rules", "devices", "domainname", "external_links", "gpus", "ipc",
                "isolation", "logging", "mem_reservation", "mem_swappiness", "memswap_limit", "models",
                "oom_kill_disable", "oom_score_adj", "pid", "pids_limit", "pre_start", "privileged", "provider",
                "pull_refresh_after", "runtime", "storage_opt", "sysctls", "umask", "use_api_socket", "userns_mode",
                "uts", "volumes_from",
            ]), at: "service \(name)")
        try validateTypes(
            service,
            strings: [
                "image", "user", "working_dir", "pull_policy", "restart", "network_mode", "platform", "container_name",
                "mac_address", "stop_signal", "stop_grace_period", "hostname",
            ],
            bools: ["init", "stdin_open", "tty"],
            arrays: ["volumes", "ports", "secrets", "configs", "post_start", "pre_stop"],
            maps: ["networks", "depends_on", "build", "deploy", "ulimits", "environment"],
            stringArrays: [
                "command", "entrypoint", "expose", "profiles", "extra_hosts", "cap_add", "cap_drop", "security_opt",
                "links", "group_add", "dns", "dns_search", "dns_opt", "label_file",
            ])
        try rejectComposeClientFeatures(service, name: name)
        platform = try platformScope.normalize(service["platform"].string)
        build =
            try service["build"] == .null
            ? nil
            : ComposeBuild(
                service["build"], servicePlatform: platform, secrets: files.secrets, platformScope: platformScope)
        watch = try ComposeWatchRule.rules(service: service, loadWatchIgnores: loadWatchIgnores)
        postStart = try service["post_start"].array.map { try ComposeLifecycleHook($0, at: "post_start") }
        preStop = try service["pre_stop"].array.map { try ComposeLifecycleHook($0, at: "pre_stop") }
        pullPolicy = try ComposePullPolicy(service["pull_policy"].string)
        guard pullPolicy != .build || build != nil else {
            throw invalid("service \(name) requires a build definition for pull_policy: build")
        }
        self.name = name
        if service["deploy"] != .null {
            let deploy = service["deploy"]
            try composeFields(
                deploy, ["replicas", "mode", "resources", "placement", "restart_policy"], at: "service \(name) deploy")
            try validateTypes(deploy, strings: ["mode"], maps: ["resources", "placement", "restart_policy"])
            guard deploy["mode"] == .null || deploy["mode"] == "replicated" else {
                throw unsupported("Compose deploy mode \(deploy["mode"].string)")
            }
            if !deploy["placement"].object.isEmpty {
                throw unsupported("Compose deploy placement constraints")
            }
        }
        replicas = try replicaCount(name, service, overriding: scaleOverride)
        hasCustomContainerName = service["container_name"] != .null
        guard !hasCustomContainerName || replicas <= 1 else {
            throw invalid("service \(name) has a fixed container_name and cannot scale to \(replicas) replicas")
        }
        containerName = hasCustomContainerName ? service["container_name"].string : "\(project)-\(name)-1"
        try checkName(containerName, limit: nil)
        guard containerName.count >= 2, !containerName.contains(where: \.isNewline) else {
            throw invalid("service \(name) requires a container_name of at least two valid characters")
        }
        hasExplicitImage = !service["image"].string.isEmpty
        guard hasExplicitImage || build != nil else {
            throw invalid("service \(name) requires an image or build definition")
        }
        image = hasExplicitImage ? service["image"].string : project + "-" + name
        if build != nil {
            try validateComposeBuildTag(image)
        } else {
            try checkSaveName(image)
        }
        var body: JSON = ["Image": .string(image)]
        if usesEnginePod { try validateComposePodServiceOptions(service, name: name) }
        // Keep the stored service hash compatible with projects created before terminal options.
        if service["stdin_open"].bool { body["OpenStdin"] = true }
        if service["tty"].bool { body["Tty"] = true }
        if !service["hostname"].string.isEmpty { body["Hostname"] = service["hostname"] }
        // Compose has merged label files and inline overrides into labels. Keep the
        // ordered source paths for recreation and never reopen the files from this snapshot.
        labelFiles = service["label_file"].strings
        guard labelFiles.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }) else {
            throw invalid("Compose label_file requires nonempty file paths without NUL")
        }
        let labels = try composeLabels(service["labels"])
        if !labels.isEmpty { body["Labels"] = .strings(labels) }
        for (key, field) in [
            ("command", "Cmd"), ("entrypoint", "Entrypoint"), ("user", "User"), ("working_dir", "WorkingDir"),
            ("stop_signal", "StopSignal"),
        ]
        where service[key] != .null {
            body[field] = service[key]
        }
        if let period = service["stop_grace_period"].optionalString {
            guard let duration = goDurationNanoseconds(period), duration >= 0 else {
                throw invalid("invalid Compose stop_grace_period for service \(name)")
            }
            // Compose's Engine create request truncates fractional seconds. Preserve an explicit zero.
            body["StopTimeout"] = .integer(duration / 1_000_000_000)
        }
        if service["environment"] != .null {
            let entries = try service["environment"].object.map { key, value -> String in
                // Compose sends a bare name for an unresolved variable and NAME= for an explicit empty value.
                if value == .null { return key }
                guard case .string(let value) = value else {
                    throw invalid("service \(name) environment values must be strings or null")
                }
                return key + "=" + value
            }
            body["Env"] = .strings(entries.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) })
        }
        var host = try composeResourceLimits(service)
        if !service["dns"].array.isEmpty {
            // Compose 5.8 sends parsed IP addresses, including canonical IPv6 spelling.
            host["Dns"] = .strings(try service["dns"].strings.map(dnsAddress))
        }
        for (key, field) in [("dns_search", "DnsSearch"), ("dns_opt", "DnsOptions"), ("group_add", "GroupAdd")]
        where !service[key].array.isEmpty {
            host[field] = service[key]
        }
        if service["init"] != .null { host["Init"] = service["init"] }
        if service["security_opt"] != .null { host["SecurityOpt"] = service["security_opt"] }
        try composeEngineSettings(service, name: name, body: &body, host: &host)
        let add = service["cap_add"].strings
        let drop = service["cap_drop"].strings
        if !add.isEmpty || !drop.isEmpty {
            // Compose 5.8's Moby client sorts and deduplicates canonical names in the create request.
            // Apple's parser also validates that the stock guest supports each requested capability.
            do {
                let caps = try Parser.capabilities(capAdd: add, capDrop: drop)
                if !add.isEmpty { host["CapAdd"] = .strings(Set(caps.capAdd).sorted()) }
                if !drop.isEmpty { host["CapDrop"] = .strings(Set(caps.capDrop).sorted()) }
            } catch {
                throw invalid("invalid Linux capability for Compose service \(name): \(error)")
            }
        }
        try composeFilesystemOptions(service, host: &host)
        let extraHosts = try service["extra_hosts"].strings.map { entry -> String in
            // Compose config emits NAME=ADDRESS for both YAML forms. The Engine splits NAME:ADDRESS
            // at the first colon, including when the address itself is IPv6.
            guard let separator = entry.firstIndex(of: "=") else { throw invalid("invalid Compose extra_hosts entry") }
            return "\(entry[..<separator]):\(entry[entry.index(after: separator)...])"
        }
        if !extraHosts.isEmpty { host["ExtraHosts"] = .strings(extraHosts.sorted()) }
        if let policy = try composeRestartPolicy(service) { host["RestartPolicy"] = policy }
        fileGrants = try files.grants(for: service)
        if service["volumes"] != .null || !fileGrants.isEmpty {
            host["Mounts"] = try composeMounts(
                service["volumes"].array + fileGrants.map(\.mount), service: name, volumes: volumes,
                occupiedTargets: Set(host["Tmpfs"].object.keys))
        }
        explicitlyExposedPorts = try composePorts(service, body: &body, host: &host)
        var namespaceOwner: String?
        let attachments = service["networks"].object
        if service["network_mode"] != .null {
            let mode = service["network_mode"].string
            if usesEnginePod && mode.hasPrefix("service:") {
                let owner = String(mode.dropFirst("service:".count))
                try checkName(owner, limit: 64)
                guard attachments.isEmpty, host["PortBindings"].isEmpty, service["mac_address"].string.isEmpty else {
                    throw invalid("a namespace-sharing service cannot attach networks or publish ports")
                }
                namespaceOwner = owner
            } else if mode.hasPrefix("service:") || mode.hasPrefix("container:") {
                let podHint =
                    mode.hasPrefix("service:")
                    ? " For a locally prepared ARM64 project that needs shared loopback, try dockair compose pod up --project-networking."
                    : ""
                throw APIError(
                    501,
                    "Compose network_mode \(mode) for service \(name) requires a shared Linux network namespace. "
                        + "Stock Apple Container uses a separate VM per service. For TCP or UDP between services, "
                        + "use a common Compose network and connect by service name." + podHint)
            }
            guard namespaceOwner != nil || ["none", "bridge"].contains(mode), attachments.isEmpty else {
                throw unsupported("Compose network_mode other than none or bridge, or combined with networks")
            }
            guard service["mac_address"].string.isEmpty else {
                throw unsupported("a Compose service MAC requires a declared network")
            }
            guard mode != "none" || host["PortBindings"].isEmpty else {
                throw unsupported("Compose port publication on network_mode none")
            }
            host["NetworkMode"] = .string(namespaceOwner.map { "container:" + project + "-" + $0 + "-1" } ?? mode)
        } else {
            var endpoints: [String: JSON] = [:]
            // Compose chooses the primary Docker network by attachment priority, breaking
            // ties by Compose key. The Engine chooses the guest gateway independently.
            let ordered = attachments.sorted {
                let a = $0.value["priority"].int
                let b = $1.value["priority"].int
                return a == b ? $0.key < $1.key : a > b
            }
            guard let primary = ordered.first?.key else {
                throw invalid("service \(name) requires a declared project network")
            }
            let prioritized = attachments.values.contains { $0["priority"] != .null || $0["gw_priority"] != .null }
            for (key, attachment) in ordered {
                guard let physicalName = networks[key] else {
                    throw invalid("service \(name) references undeclared network \(key)")
                }
                if attachment != .null {
                    try composeFields(
                        attachment, ["aliases", "priority", "gw_priority", "mac_address"],
                        at: "service \(name) network attachment")
                    try validateTypes(
                        attachment, strings: ["mac_address"], ints: ["priority", "gw_priority"],
                        stringArrays: ["aliases"])
                }
                let aliases = Set([name] + attachment["aliases"].strings).sorted()
                var endpoint: JSON = ["Aliases": .strings(aliases)]
                if prioritized { endpoint["GwPriority"] = .integer(attachment["gw_priority"].int) }
                var mac = attachment["mac_address"].string
                if key == primary {
                    host["NetworkMode"] = .string(physicalName)
                    let serviceMAC = service["mac_address"].string
                    if !serviceMAC.isEmpty {
                        guard mac.isEmpty || mac == serviceMAC else {
                            throw invalid("service \(name) mac_address conflicts with network \(key)")
                        }
                        mac = serviceMAC
                    }
                }
                if !mac.isEmpty { endpoint["MacAddress"] = .string(mac) }
                endpoints[physicalName] = endpoint
            }
            body["NetworkingConfig"] = ["EndpointsConfig": .object(endpoints)]
        }
        body["HostConfig"] = host
        if attachments.isEmpty {
            try validateResolverOptions(host)
        } else {
            try validateManagedDNS(body)
        }
        if service["healthcheck"] != .null { body["Healthcheck"] = try composeHealthcheck(service["healthcheck"]) }
        applyComposeLinks(links, project: project, index: 1, config: &body)
        try validateCreate(body, enginePod: usesEnginePod)
        // Report pod-only limits now rather than after project networks and volumes exist.
        if usesEnginePod { try EnginePodMember.validatePodOptions(body) }
        config = body
        var dependencies = try service["depends_on"].object.mapValues { edge in
            try composeFields(edge, ["condition", "required", "restart"], at: "service \(name) dependency")
            try validateTypes(edge, strings: ["condition"], bools: ["required", "restart"])
            guard let condition = ComposeDependencyCondition(rawValue: edge["condition"].string) else {
                throw unsupported("Compose dependency condition \(edge["condition"].string)")
            }
            return ComposeDependency(
                condition: condition, required: edge["required"] != false, restart: edge["restart"].bool)
        }
        if includeLinkDependencies {
            for link in links where dependencies[link.service] == nil {
                dependencies[link.service] = ComposeDependency(condition: .started, required: true, restart: true)
            }
        }
        if let owner = namespaceOwner {
            let edge = dependencies[owner]
            dependencies[owner] = ComposeDependency(
                condition: edge?.condition ?? .started, required: true, restart: edge?.restart ?? false)
        }
        dependencyRules = dependencies
        self.namespaceOwner = namespaceOwner
    }
}

private func composeRestartPolicy(_ service: JSON) throws -> JSON? {
    let deploy = service["deploy"]["restart_policy"]
    let condition: String
    let attempts: Int64
    if deploy != .null {
        // The local Compose Engine request uses the entire deploy policy in preference to restart.
        // Swarm delay and window cannot be implemented by the local restart supervisor.
        try composeFields(deploy, ["condition", "max_attempts"], at: "deploy.restart_policy")
        try validateTypes(deploy, strings: ["condition"], ints: ["max_attempts"])
        condition = deploy["condition"].string
        attempts = deploy["max_attempts"].int
    } else if let restart = service["restart"].optionalString, !restart.isEmpty {
        let parts = restart.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        condition = String(parts[0])
        if parts.count == 2 {
            guard !condition.isEmpty, let count = Int64(parts[1]) else {
                throw invalid("invalid retry count in Compose restart: \(restart)")
            }
            attempts = count
        } else {
            attempts = 0
        }
    } else {
        return nil
    }
    let name =
        switch condition {
        case "none": "no"
        case "any": "always"
        default: condition
        }
    var policy: JSON = ["Name": .string(name)]
    // Preserve existing config hashes for short policies without a retry limit.
    if attempts != 0 { policy["MaximumRetryCount"] = .integer(attempts) }
    return policy
}

private func composeResourceLimits(_ service: JSON) throws -> JSON {
    let resources = service["deploy"]["resources"]
    let limits = resources["limits"]
    if resources != .null {
        try composeFields(resources, ["limits", "reservations"], at: "deploy.resources")
        try validateTypes(resources, maps: ["limits", "reservations"])
    }
    if limits != .null {
        try composeFields(limits, ["memory", "cpus", "pids"], at: "deploy.resources.limits")
        try validateTypes(limits, ints: ["pids"])
    }
    func value(_ name: String, alias: String) throws -> JSON {
        let local = service[alias]
        let limit = limits[name]
        guard local == .null || limit == .null || local == limit else {
            throw invalid("Compose \(alias) and deploy.resources.limits.\(name) disagree")
        }
        return local == .null ? limit : local
    }
    var host: JSON = [:]
    let ulimits = service["ulimits"].object
    if !ulimits.isEmpty {
        // Docker Compose omits zero-valued soft and hard fields from normalized JSON.
        // Sort the Engine array so limit order and scalar vs. mapping syntax do not affect recreation.
        host["Ulimits"] = .array(
            try ulimits.sorted { $0.key < $1.key }.map { name, limit -> JSON in
                if case .integer = limit {
                    return ["Name": .string(name), "Soft": limit, "Hard": limit]
                }
                try composeFields(limit, ["soft", "hard"], at: "ulimits.\(name)")
                for (bound, value) in limit.object {
                    guard case .integer = value else {
                        throw invalid("Compose ulimits.\(name).\(bound) must be an integer")
                    }
                }
                return ["Name": .string(name), "Soft": limit.object["soft"] ?? 0, "Hard": limit.object["hard"] ?? 0]
            })
    }
    let memory = try value("memory", alias: "mem_limit")
    if memory != .null {
        host["Memory"] = try composeByteCount(memory, field: "memory limit")
    }
    let cpus = try value("cpus", alias: "cpus")
    if cpus != .null {
        guard case .integer(let count) = cpus, count >= 0, count <= Int64.max / 1_000_000_000 else {
            throw invalid("Compose cpus must be a whole vCPU count")
        }
        host["NanoCpus"] = .integer(count * 1_000_000_000)
    }
    // Compose 5.8 (create.go setLimits and setReservations) applies a pids limit only when it is
    // positive, and sends memory and device reservations. CPU, pids and generic resource
    // reservations only guide Swarm scheduling, so Compose leaves them out of the request.
    if limits["pids"].int > 0 { host["PidsLimit"] = limits["pids"] }
    let reservations = resources["reservations"]
    if reservations != .null {
        try composeFields(
            reservations, ["cpus", "memory", "pids", "devices", "generic_resources"],
            at: "deploy.resources.reservations")
        try validateTypes(reservations, arrays: ["devices", "generic_resources"])
        if reservations["memory"] != .null {
            let bytes = try composeByteCount(reservations["memory"], field: "memory reservation")
            if !bytes.isEmpty { host["MemoryReservation"] = bytes }
        }
        let devices = reservations["devices"].array.map { device -> JSON in
            [
                "Capabilities": [device["capabilities"]], "Count": device["count"], "DeviceIDs": device["device_ids"],
                "Driver": device["driver"], "Options": device["options"],
            ]
        }
        if !devices.isEmpty { host["DeviceRequests"] = .array(devices) }
    }
    return host
}

func composeFields(_ node: JSON, _ allowed: Set<String>, at location: String, allowExtensions: Bool = false) throws {
    guard case .object(let object) = node else { throw invalid("expected an object for Compose \(location)") }
    if let key = object.keys.sorted().first(where: { !allowed.contains($0) && !(allowExtensions && $0.hasPrefix("x-")) }
    ) {
        throw unsupported("Compose \(location) option \(key)")
    }
}

private func composeLabels(_ value: JSON, volume: Bool = false) throws -> [String: String] {
    if value == .null { return [:] }
    guard case .object(let labels) = value else { throw invalid("normalized Compose labels must be a string map") }
    for (key, value) in labels {
        guard case .string(let text) = value, !key.isEmpty, !key.contains("\0"), !text.contains("\0") else {
            throw invalid("Compose labels require a nonempty key and string value without NUL")
        }
        if ["com.dockair.compose", "com.docker.compose", "io.dockair"].contains(where: {
            key == $0 || key.hasPrefix($0 + ".")
        }) || (volume && key == anonymousVolumeLabel) {
            throw invalid("reserved Compose resource label \(key)")
        }
    }
    return value.stringMap
}

func composePorts(_ service: JSON, body: inout JSON, host: inout JSON) throws -> [String: JSON] {
    var exposed: [String: JSON] = [:]
    var bindings: [String: [JSON]] = [:]
    for port in service["ports"].array {
        try composeFields(
            port, ["name", "app_protocol", "mode", "protocol", "host_ip", "target", "published"], at: "port")
        try validateTypes(
            port, strings: ["name", "app_protocol", "mode", "protocol", "host_ip", "published"], ints: ["target"])
        guard ["", "ingress", "host"].contains(port["mode"].string) else { throw unsupported("Compose port mode") }
        let key = "\(port["target"].int)/\(port["protocol"].optionalString ?? "tcp")"
        var binding: JSON = ["HostPort": .string(port["published"].string)]
        if port["host_ip"] != .null { binding["HostIp"] = port["host_ip"] }
        bindings[key, default: []].append(binding)
    }
    for entry in service["expose"].strings {
        let parts = entry.split(separator: "/", omittingEmptySubsequences: false)
        guard let range = parts.first, parts.count <= 2 else { throw invalid("invalid Compose exposed port \(entry)") }
        let bounds = range.split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count <= 2, let first = UInt16(bounds.first ?? ""), first > 0,
            let last = UInt16(bounds.last ?? ""), first <= last,
            bounds.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } })
        else { throw invalid("invalid Compose exposed port \(entry)") }
        let proto = parts.count == 2 ? String(parts[1]) : "tcp"
        for number in first...last { exposed["\(number)/\(proto)"] = [:] }
    }
    // validateCreate applies the same protocol, IPv4, port and binding limits as docker run.
    let all = exposed.merging(bindings.mapValues { _ in JSON.object([:]) }) { value, _ in value }
    if !all.isEmpty { body["ExposedPorts"] = .object(all) }
    if !bindings.isEmpty { host["PortBindings"] = .object(bindings.mapValues(JSON.array)) }
    return exposed
}

private func composeMounts(
    _ mounts: [JSON], service: String, volumes: [String: String], occupiedTargets: Set<String>
) throws -> JSON {
    var targets = occupiedTargets
    return .array(
        try mounts.map { mount in
            try composeFields(
                mount, ["type", "source", "target", "read_only", "volume", "bind", "tmpfs", "consistency"],
                at: "service \(service) mount")
            try validateTypes(
                mount, strings: ["type", "source", "target", "consistency"], bools: ["read_only"],
                maps: ["bind", "volume", "tmpfs"])
            let target = try composeMountTarget(mount["target"].string)
            guard targets.insert(target).inserted else { throw invalid("duplicate Compose mount target \(target)") }
            if mount["type"] != "tmpfs", mount["tmpfs"] != .null {
                throw invalid("tmpfs options on a non-tmpfs Compose mount")
            }
            var result: JSON = [
                "Type": mount["type"], "Target": .string(target), "ReadOnly": .bool(mount["read_only"].bool),
            ]
            if mount["consistency"] != .null { result["Consistency"] = mount["consistency"] }
            switch mount["type"].string {
            case "tmpfs":
                guard mount["source"].string.isEmpty, mount["bind"] == .null, mount["volume"] == .null else {
                    throw invalid("a Compose tmpfs mount cannot specify a source, bind or volume options")
                }
                if mount["tmpfs"] != .null { result["TmpfsOptions"] = try composeTmpfsOptions(mount["tmpfs"]) }
                _ = try tmpfsMountOptions(result)
            case "volume":
                guard mount["volume"].object.isEmpty, mount["bind"] == .null else {
                    throw unsupported("Compose volume mount options")
                }
                if !mount["source"].string.isEmpty {
                    guard let source = volumes[mount["source"].string] else {
                        throw invalid("undeclared Compose volume \(mount["source"].string)")
                    }
                    result["Source"] = .string(source)
                }
            case "bind":
                let source = mount["source"].string
                guard source.hasPrefix("/"), !source.contains(where: { ":,\0".contains($0) }) else {
                    throw invalid("Compose bind source must be a normalized absolute host path")
                }
                guard mount["volume"] == .null else { throw invalid("volume options on a Compose bind mount") }
                let options = mount["bind"]
                if options != .null {
                    try composeFields(options, ["create_host_path", "selinux"], at: "service \(service) bind")
                    try validateTypes(options, strings: ["selinux"], bools: ["create_host_path"])
                    // As with -v on this runtime, SELinux relabel hints have no effect on the macOS share.
                    guard ["", "z", "Z"].contains(options["selinux"].string) else {
                        throw unsupported("Compose SELinux bind option \(options["selinux"].string)")
                    }
                }
                result["Source"] = mount["source"]
                result["BindOptions"] = ["CreateMountpoint": .bool(options["create_host_path"] != .bool(false))]
            default: throw unsupported("Compose mount type \(mount["type"].string)")
            }
            return result
        })
}

private func composeHealthcheck(_ health: JSON) throws -> JSON {
    try composeFields(
        health, ["test", "interval", "timeout", "retries", "start_period", "start_interval", "disable"],
        at: "healthcheck")
    try validateTypes(health, bools: ["disable"], ints: ["retries"], stringArrays: ["test"])
    var result: JSON = [:]
    if health["disable"].bool { return ["Test": ["NONE"]] }
    if health["test"] != .null { result["Test"] = health["test"] }
    if health["retries"] != .null { result["Retries"] = health["retries"] }
    for (key, field) in [
        ("interval", "Interval"), ("timeout", "Timeout"), ("start_period", "StartPeriod"),
        ("start_interval", "StartInterval"),
    ]
    where health[key] != .null {
        guard let duration = goDurationNanoseconds(health[key].string), duration >= 0 else {
            throw invalid("invalid Compose healthcheck \(key)")
        }
        result[field] = .integer(duration)
    }
    return result
}
