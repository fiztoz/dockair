import CryptoKit
import Darwin
import Foundation
import NIOCore

public enum ComposeOperation: Sendable {
    case up(wait: Bool, build: ComposeBuildMode = .automatic, only: [String] = [], waitTimeout: Int64 = 0)
    case start(wait: Bool, services: [String] = [], waitTimeout: Int64 = 0)
    case restart(services: [String] = [], noDeps: Bool = false)
    case build(services: [String])
    case stop(services: [String] = [])
    case down
    case downWithVolumes
    case downRemovingOrphans(volumes: Bool)

    public static var build: Self { .build(services: []) }
}

public enum ComposeBuildMode: Sendable { case automatic, always, never }

/// Attestations and sibling platform updates can change an OCI index while this guest's manifest stays the same.
/// Older gateways and containers may have only the index ID.
func composeImageMatchesContainer(_ image: JSON?, container: JSON) -> Bool {
    guard let image else { return true }
    let selected = image["ImageManifestDescriptor"]["digest"].string
    let running = container["ImageManifestDescriptor"]["digest"].string
    if selected.hasPrefix("sha256:"), isDigestOnlyImageReference(selected),
        running.hasPrefix("sha256:"), isDigestOnlyImageReference(running)
    {
        return running == selected
    }
    let root = image["Id"].string
    return !root.isEmpty && container["Image"].string == root
}

/// Without a listening gateway the CLI can still normalize and validate the stock model.
/// A lifecycle operation checks the actual backend again under the project lock before mutation.
public func composeEnginePodProject(socket: String) async throws -> String? {
    let reply: HTTPResult
    do {
        reply = try await requestDaemon(socket: socket)
    } catch let error as IOError where [ENOENT, ENOTDIR, ECONNREFUSED].contains(error.errnoCode) {
        return nil
    }
    guard reply.status == 200 else { throw conflict("DockAir gateway is unavailable at " + socket) }
    return try composeEnginePodProject(status: JSON.decode(reply.body))
}

func composeEnginePodProject(status: JSON) throws -> String? {
    guard status["integration"] == "XPC", status["runtime"] == "ready" else {
        throw APIError(502, "invalid DockAir gateway status")
    }
    switch status["enginePodProject"] {
    case .null: return nil
    case .string(let project):
        try ComposePodPlan.validateProjectName(project)
        return project
    default: throw APIError(502, "invalid Engine pod project in the gateway status")
    }
}

public struct ComposeOrchestrator: Sendable {
    public let project: ComposeProject
    public let socket: String
    private let builder: String

    public init(project: ComposeProject, socket: String, builder: String? = nil) {
        self.project = project
        self.socket = socket
        self.builder =
            [builder, ProcessInfo.processInfo.environment["BUILDX_BUILDER"]]
            .compactMap { $0 }.first { !$0.isEmpty } ?? "default"
    }

    private let projectLabel = "com.dockair.compose.project"
    private let serviceLabel = "com.dockair.compose.service"
    private let containerNameLabel = "com.dockair.compose.container-name"
    private let networkLabel = "com.dockair.compose.network"
    private let internalNetworksLabel = "com.dockair.compose.internal-network-ids"
    private let volumeLabel = "com.dockair.compose.volume"
    private let volumeOptionsLabel = "com.dockair.compose.volume-options"
    private let hashLabel = "com.dockair.compose.config-hash"

    public func run(_ operation: ComposeOperation) async throws {
        let names: [String]
        switch operation {
        case .start(_, let services, _), .up(_, _, let services, _): names = services
        default: names = []
        }
        if !names.isEmpty {
            let selection = Set(names)
            if let unknown = selection.subtracting(project.services.map(\.name)).sorted().first {
                throw invalid("unknown Compose service \(unknown)")
            }
            try await run(operation, selecting: selection, rebuilding: [])
        } else {
            try await run(operation, selecting: nil, rebuilding: [])
        }
    }

    /// Create an unstarted, ID-pinned one-off. The caller can attach before starting it so
    /// fast commands preserve their output and exit status, including with AutoRemove.
    public func prepareOneOff(service name: String, options: ComposeRunOptions) async throws -> String {
        guard !project.usesEnginePod else { throw unsupported("one-off services in an Engine-managed pod") }
        guard let service = project.services.first(where: { $0.name == name }) else {
            throw invalid("unknown Compose service \(name)")
        }
        let oneOff = try ComposeOneOff(project: project, service: service, options: options)
        return try await withProjectLock(wait: true) { status in
            guard try await request("/containers/\(oneOff.name)/json", allowMissing: true) == .null else {
                throw conflict("container name is already in use: \(oneOff.name)")
            }
            guard
                let id = try await reconcileProject(
                    .up(wait: false, build: options.build), selection: [name], rebuilding: [], watchScope: nil,
                    status: status, afterStart: nil, oneOff: oneOff)
            else { throw APIError(502, "missing one-off container ID for \(name)") }
            return id
        }
    }

    func run(
        _ operation: ComposeOperation, selecting selection: Set<String>?, rebuilding: Set<String>,
        watchScope: Set<String>? = nil,
        afterStart: ((ComposeService, String) async throws -> Void)? = nil
    ) async throws {
        let needsPodState: Bool
        if case .up = operation { needsPodState = project.usesEnginePod } else { needsPodState = false }
        try await withProjectLock(podState: needsPodState) { status in
            _ = try await reconcileProject(
                operation, selection: selection, rebuilding: rebuilding, watchScope: watchScope, status: status,
                afterStart: afterStart)
        }
    }

    func withProjectLock<T>(wait: Bool = false, podState: Bool = false, _ body: (JSON) async throws -> T) async throws
        -> T
    {
        // Serialize CLI up/down across processes using the same socket directory. The directory
        // inode outlives each IPC connection and the kernel releases the lock if the CLI exits.
        let directory = URL(fileURLWithPath: socket).resolvingSymlinksInPath().deletingLastPathComponent().path
        let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard wait else { throw conflict("another Compose operation is active in \(directory)") }
            try await Task.sleep(for: .milliseconds(50))
        }
        // A forked process can hold the open-file description until exec, even with O_CLOEXEC.
        defer { flock(descriptor, LOCK_UN) }
        let status = try await request(podState ? "/dockair/status?compose-pod-state=1" : "/dockair/status")
        guard status["integration"].string == "XPC", status["runtime"].string == "ready" else {
            throw conflict("DockAir gateway is unavailable at \(socket)")
        }
        return try await body(status)
    }

    private func reconcileProject(
        _ operation: ComposeOperation, selection: Set<String>?, rebuilding: Set<String>, watchScope: Set<String>?,
        status: JSON, afterStart: ((ComposeService, String) async throws -> Void)?, oneOff: ComposeOneOff? = nil
    ) async throws -> String? {
        if case .build(let names) = operation {
            let selected = Set(names)
            if let unknown = selected.subtracting(project.services.map(\.name)).sorted().first {
                throw invalid("no such service: \(unknown)")
            }
            let targets = project.services.filter { selected.isEmpty || selected.contains($0.name) }
            _ = try await prepareImages(existing: [:], mode: .always, buildsOnly: true, services: targets)
            return nil
        }
        guard project.usesEnginePod == (status["enginePodProject"] == .string(project.name)) else {
            throw conflict("Compose backend selection changed; retry using the selected project gateway")
        }
        if project.usesEnginePod {
            guard status["composeEnginePodLifecycle"].bool else {
                throw unsupported("custom Compose on this version of the project pod gateway")
            }
        }
        if case .restart(let names, let noDeps) = operation {
            try await restartServices(names, noDeps: noDeps)
            return nil
        }
        if case .stop(let names) = operation {
            let selected = Set(names)
            if let unknown = selected.subtracting(project.services.map(\.name)).sorted().first {
                throw invalid("unknown Compose service \(unknown)")
            }
            // Inspect every selected service before stopping any. An interrupted replacement may
            // leave an owned stage, and a foreign name collision must leave running services intact.
            let targets = project.services.filter { selected.isEmpty || selected.contains($0.name) }
            let inventory = try await replicas(for: targets)
            for service in targets.reversed() {
                for replica in inventory[service.name, default: []].reversed() {
                    for container in replica.containers {
                        try await preStop(container, service: service)
                        try await stopContainer(container["Id"].string)
                    }
                }
            }
            return nil
        }

        let onlyNamed: Bool
        if case .up(_, _, let only, _) = operation { onlyNamed = !only.isEmpty } else { onlyNamed = false }
        var selected = selection ?? Set(project.services.map(\.name))
        if rebuilding.isEmpty && oneOff?.noDeps != true && !onlyNamed {
            for service in project.services.reversed() where selected.contains(service.name) {
                selected.formUnion(service.dependencyRules.keys)
            }
        } else if !rebuilding.isEmpty {
            // Watch creates the rebuilt services and their downstream consumers within its active project.
            selected = rebuilding
            for service in project.services where watchScope?.contains(service.name) != false {
                if !selected.isDisjoint(with: service.dependencyRules.keys) { selected.insert(service.name) }
            }
        }
        let services = project.services.filter { selected.contains($0.name) }
        let networkNames = Set(services.flatMap { $0.config["NetworkingConfig"]["EndpointsConfig"].object.keys })
        let volumeNames = Set(services.flatMap { $0.config["HostConfig"]["Mounts"].array }.map { $0["Source"].string })
        let allResources = selection == nil && rebuilding.isEmpty
        let networks = project.networks.filter { allResources || networkNames.contains($0.value) }
        let volumes = project.volumes.filter { allResources || volumeNames.contains($0.value) }
        let starting: Bool
        if case .up = operation { starting = true } else { starting = false }
        let records = try await request("/containers/json?all=1").array
        var inventory = try await replicas(for: services.filter { $0.name != oneOff?.service }, records: records)
        if case .start(let wait, _, let timeout) = operation {
            var ids: [String: [String]] = [:]
            let requested = selection ?? Set(services.map(\.name))
            let required = Set(services.flatMap { $0.dependencyRules.filter { $0.value.required }.keys })
            for service in services {
                let replicas = inventory[service.name, default: []]
                guard replicas.allSatisfy({ $0.staged == nil }) else {
                    throw conflict("service \(service.name) has a pending replacement; run up to finish it")
                }
                let existing = replicas.compactMap { $0.current?["Id"].string }
                if existing.isEmpty && service.replicas > 0 {
                    if !requested.contains(service.name) && !required.contains(service.name) { continue }
                    throw missing("existing Compose service container", service.containerName)
                }
                ids[service.name] = existing
            }
            let requiredWaits = requiredConditions(services.filter { !ids[$0.name, default: []].isEmpty })
            for service in services where !ids[service.name, default: []].isEmpty {
                try await awaitDependencies(of: service, ids: ids, requiredWaits: requiredWaits, timeout: timeout)
                for id in ids[service.name, default: []] {
                    try await startContainer(id, service: service)
                }
            }
            if wait { try await awaitProject(services, ids: ids, timeout: timeout) }
            return nil
        }
        var networkIDs: [String: String] = [:]
        var internalNetworks = project.internalNetworks.intersection(networks.values)
        for (key, name) in networks.sorted(by: { $0.key < $1.key }) {
            let external = project.externalNetworks.contains(name)
            if external && !starting { continue }
            let network = try await request("/networks/" + name, allowMissing: true)
            guard network != .null else {
                if external { throw missing("external Compose network", name) }
                continue
            }
            guard network["Name"].string == name, network["Driver"].string == "bridge", !network["Id"].string.isEmpty,
                external
                    || (network["Labels"][projectLabel].string == project.name
                        && matchesBackend(network["Labels"]) && network["Labels"][networkLabel].string == key)
            else { throw conflict("network \(name) belongs to another project or orchestrator") }
            if starting && !external {
                try checkResourceLabels(network, expected: project.networkLabels[key, default: [:]], kind: "network")
            }
            if starting {
                let wantsInternal = project.internalNetworks.contains(name)
                if external && wantsInternal && !network["Internal"].bool {
                    throw conflict("external Compose network \(name) must be internal")
                }
                if !external && network["Internal"].bool != wantsInternal {
                    throw conflict("network \(name) changed its internal setting; run compose down and then up")
                }
                if network["Internal"].bool { internalNetworks.insert(name) }
            }
            networkIDs[name] = network["Id"].string
        }
        var volumeInstances: [String: String] = [:]
        var exclusiveVolumes: Set<String> = []
        for (key, name) in volumes.sorted(by: { $0.key < $1.key }) {
            if project.externalVolumes.contains(name) {
                if !starting { continue }
                let volume = try await request("/volumes/" + name + "?dockair-external-instance=1", allowMissing: true)
                guard volume != .null else { throw missing("external Compose volume", name) }
                guard volume["Name"].string == name, volume["Driver"].string == "local",
                    let instance = volume["DockAirInstance"].optionalString, instance.hasPrefix("external-")
                else { throw conflict("external volume \(name) requires an identifiable local DockAir volume") }
                volumeInstances[name] = instance
                if volume["Options"]["type"].string == "ext4" { exclusiveVolumes.insert(name) }
                continue
            }
            if project.volumeOptions[key]?.raw["type"].string == "ext4" { exclusiveVolumes.insert(name) }
            let volume = try await request("/volumes/" + name, allowMissing: true)
            guard volume != .null else { continue }
            if volume["Options"]["type"].string == "ext4" { exclusiveVolumes.insert(name) }
            let expected: ComposeVolumeOptions?
            if case .up = operation { expected = project.volumeOptions[key] } else { expected = nil }
            volumeInstances[name] = try volumeInstance(volume, key: key, name: name, expected: expected)
        }
        switch operation {
        case .build, .stop, .start, .restart: return nil
        case .up(let wait, let mode, _, let timeout):
            if !internalNetworks.isEmpty && !status["composeInternalNetworking"].bool {
                throw unsupported("Compose internal networks require a gateway with internal networking support")
            }
            if project.usesEnginePod {
                guard services.allSatisfy({ $0.replicas == 1 && !$0.hasCustomContainerName }) else {
                    throw unsupported("scaled or custom-named services in an Engine-managed pod")
                }
                guard
                    networks.values.allSatisfy({
                        !project.externalNetworks.contains($0) && !internalNetworks.contains($0)
                    }),
                    volumes.keys.allSatisfy({ project.volumeOptions[$0]?.identity.isEmpty == true })
                else {
                    throw unsupported(
                        "external or internal networks and volume driver options in an Engine-managed pod")
                }
            }
            let preservingScale = !rebuilding.isEmpty
            let active = services.filter {
                $0.name == oneOff?.service
                    || (preservingScale ? !inventory[$0.name, default: []].isEmpty : $0.replicas > 0)
            }
            var existing: [String: [JSON?]] = [:]
            for service in active {
                for grant in service.fileGrants { _ = try grant.fileIdentity() }
                if service.name == oneOff?.service { continue }
                let count = preservingScale ? inventory[service.name, default: []].count : service.replicas
                try service.validateReplicaPlacement(count: count)
                if count > 1 {
                    for mount in service.config["HostConfig"]["Mounts"].array where mount["Type"] == "volume" {
                        let name = mount["Source"].string
                        if exclusiveVolumes.contains(name) {
                            throw conflict("ext4 volume \(name) cannot serve \(count) replicas of \(service.name)")
                        }
                    }
                }
                let wanted = inventory[service.name, default: []].filter {
                    preservingScale || $0.index <= service.replicas
                }
                if preservingScale || wanted.count == service.replicas {
                    existing[service.name] = wanted.map(\.current)
                }
            }
            let images = try await prepareImages(
                existing: existing, mode: mode, services: active, rebuilding: rebuilding)
            for (key, name) in networks.sorted(by: { $0.key < $1.key }) where networkIDs[name] == nil {
                var labels = project.networkLabels[key, default: [:]]
                labels[projectLabel] = project.name
                labels[networkLabel] = key
                if project.usesEnginePod {
                    labels["com.dockair.compose.backend"] = "engine-pod"
                    labels["com.docker.compose.project"] = project.name
                    labels["com.docker.compose.network"] = key
                }
                let created = try await request(
                    "/networks/create", method: "POST",
                    body: [
                        "Name": .string(name), "Internal": .bool(project.internalNetworks.contains(name)),
                        "Labels": .strings(labels),
                    ])
                guard !created["Id"].string.isEmpty else {
                    throw APIError(502, "network response has no ID for \(name)")
                }
                networkIDs[name] = created["Id"].string
            }
            for (key, name) in volumes.sorted(by: { $0.key < $1.key }) where volumeInstances[name] == nil {
                guard let options = project.volumeOptions[key] else { throw invalid("missing Compose volume \(key)") }
                var labels = project.volumeLabels[key, default: [:]]
                labels[projectLabel] = project.name
                labels[volumeLabel] = key
                if project.usesEnginePod {
                    labels["com.dockair.compose.backend"] = "engine-pod"
                    labels["com.docker.compose.project"] = project.name
                    labels["com.docker.compose.volume"] = key
                }
                labels[composeVolumeInstanceLabel] = newID()
                if !options.identity.isEmpty { labels[volumeOptionsLabel] = options.identity }
                // The physical backing is selected only on creation. Keep the user's original
                // option identity so an existing disk is never relabeled, reformatted or replaced.
                let backing: JSON =
                    !project.usesEnginePod && project.sharedVolumeKeys.contains(key)
                    ? ["type": "directory"] : options.raw
                let created = try await request(
                    "/volumes/create", method: "POST",
                    body: [
                        "Name": .string(name), "Driver": "local",
                        "Labels": .strings(labels), "DriverOpts": backing,
                    ])
                // Docker returns an existing volume if another client wins a concurrent create.
                volumeInstances[name] = try volumeInstance(created, key: key, name: name, expected: options)
            }
            // Prepare the complete cold topology before first start. In a live project,
            // a new namespace owner must start before the gateway can enroll its followers.
            if project.usesEnginePod && !status["composeEnginePodRunning"].bool {
                for service in active where inventory[service.name, default: []].isEmpty {
                    let name = service.containerName
                    let id = try await create(
                        service, index: 1, named: name, replacing: nil, image: images[service.name],
                        configHash: configHash(service), networks: networkIDs, volumes: volumeInstances)
                    guard let current = try await ownedContainer(name, service: service, index: 1),
                        current["Id"] == .string(id)
                    else { throw conflict("new pod container changed before start: " + name) }
                    inventory[service.name] = [Replica(index: 1, name: name, current: current)]
                }
            }
            var ids: [String: [String]] = [:]
            let requiredWaits = requiredConditions(active)
            var restartTargets: [String: [String]] = [:]
            var namespaceFollowers: [String: [String]] = [:]
            for consumer in active {
                let copies = inventory[consumer.name, default: []].compactMap { $0.current?["Id"].string }
                if let provider = consumer.namespaceOwner {
                    namespaceFollowers[provider, default: []] += copies
                }
                for (provider, edge) in consumer.dependencyRules
                where edge.restart || provider == consumer.namespaceOwner {
                    restartTargets[provider, default: []] += copies
                }
            }
            // A consumer with several updated providers or provider replicas only needs one restart.
            var stoppedConsumers: Set<String> = []
            for service in services {
                if let oneOff, service.name == oneOff.service {
                    if !oneOff.noDeps {
                        try await awaitDependencies(of: service, ids: ids, requiredWaits: requiredWaits)
                    }
                    for grant in service.fileGrants { _ = try grant.fileIdentity() }
                    return try await create(
                        service, index: nil, named: oneOff.name, replacing: nil, image: images[service.name],
                        configHash: nil, networks: networkIDs, volumes: volumeInstances, oneOffConfig: oneOff.config)
                }
                let observed = inventory[service.name, default: []]
                let byIndex = Dictionary(uniqueKeysWithValues: observed.map { ($0.index, $0) })
                // A watch rebuild uses the actual indexes left by up --scale. A normal up reconciles the declaration.
                let indices =
                    preservingScale
                    ? AnySequence(observed.map(\.index))
                    : AnySequence((0..<service.replicas).lazy.map { $0 + 1 })
                ids[service.name] = []
                if preservingScale ? !observed.isEmpty : service.replicas > 0 {
                    try await awaitDependencies(
                        of: service, ids: ids, requiredWaits: requiredWaits,
                        scope: preservingScale || onlyNamed ? selected : nil, timeout: oneOff == nil ? timeout : 120)
                    // All replicas of this service must consume the same revision of its host file grants.
                    let hash = try configHash(service)
                    let internalIDs = internalNetworks.intersection(
                        service.config["NetworkingConfig"]["EndpointsConfig"].object.keys
                    )
                    .compactMap { networkIDs[$0] }.sorted().joined(separator: ",")
                    for index in indices {
                        try Task.checkCancellation()
                        let replica = byIndex[index] ?? Replica(index: index, name: service.instanceName(index))
                        let id = try await reconcile(
                            service, replica: replica, expectedHash: hash, image: images[service.name],
                            networks: networkIDs, volumes: volumeInstances, internalIDs: internalIDs,
                            forceRecreate: rebuilding.contains(service.name),
                            followers: namespaceFollowers[service.name, default: []]
                        ) {
                            for id in restartTargets[service.name, default: []] where !stoppedConsumers.contains(id) {
                                try await stopContainer(id)
                                stoppedConsumers.insert(id)
                            }
                        }
                        ids[service.name, default: []].append(id)
                        try await afterStart?(service, id)
                    }
                }
                // Keep surplus instances until this service's desired instances have started.
                for replica in observed.reversed() where !preservingScale && replica.index > service.replicas {
                    for container in replica.containers { try await removeContainer(container) }
                }
            }
            if wait { try await awaitProject(services, ids: ids, timeout: timeout) }
        case .down, .downWithVolumes, .downRemovingOrphans:
            let removeVolumes: Bool
            var targets: [JSON] = []
            if case .downRemovingOrphans(let volumes) = operation {
                removeVolumes = volumes
                targets = try await orphanContainers(in: records)
            } else if case .downWithVolumes = operation {
                removeVolumes = true
            } else {
                removeVolumes = false
            }
            for service in services.reversed() {
                for replica in inventory[service.name, default: []].reversed() {
                    targets += replica.containers
                }
            }
            let ids = Set(targets.map { $0["Id"].string })
            let retained = records.filter {
                $0["Labels"][projectLabel].string == project.name && !ids.contains($0["Id"].string)
            }
            for record in retained {
                if let owner = composeNamespaceOwner(record), ids.contains(owner) {
                    throw conflict(
                        "retained container \(record["Names"].strings.joined()) uses a service namespace being removed; include its profile or use --remove-orphans for an undeclared service"
                    )
                }
            }
            targets = try composeTeardownOrder(targets)
            let retainedNetworks = Set(retained.flatMap { $0["NetworkSettings"]["Networks"].object.keys })
            let retainedVolumes = Set(retained.flatMap { $0["Mounts"].array.compactMap { $0["Name"].optionalString } })
            if removeVolumes {
                try checkComposeExternalTeardown(
                    status: status, external: project.externalVolumes, containers: targets)
            }
            for target in targets {
                let name = target["Config"]["Labels"][serviceLabel].string
                if let service = services.first(where: { $0.name == name }) {
                    try await preStop(target, service: service)
                }
                do {
                    try await removeContainer(target, volumes: removeVolumes)
                } catch {
                    guard try await request("/containers/" + target["Id"].string + "/json", allowMissing: true) == .null
                    else {
                        throw error
                    }
                    // A lost response can hide a completed DELETE. Retry by ID so the
                    // gateway can also finish any pending release of this container's image.
                    try await removeContainer(target, volumes: removeVolumes)
                }
            }
            for (name, id) in networkIDs.sorted(by: { $0.key < $1.key }) {
                if retainedNetworks.contains(name) {
                    FileHandle.standardError.write(
                        Data("Network \(name) is still in use by a retained container.\n".utf8))
                    continue
                }
                _ = try await request("/networks/" + id, method: "DELETE", allowMissing: true)
            }
            if removeVolumes {
                for (name, instance) in volumeInstances.sorted(by: { $0.key < $1.key }) {
                    if retainedVolumes.contains(name) {
                        FileHandle.standardError.write(
                            Data("Volume \(name) is still in use by a retained container.\n".utf8))
                        continue
                    }
                    _ = try await request(
                        "/volumes/\(name)?dockair-volume-instance=\(name):\(instance)", method: "DELETE",
                        allowMissing: true)
                }
            }
        }
        return nil
    }

    private func reconcile(
        _ service: ComposeService, replica: Replica, expectedHash: String, image: JSON?, networks: [String: String],
        volumes: [String: String], internalIDs: String, forceRecreate: Bool, followers: [String],
        beforeReplacing: () async throws -> Void
    ) async throws -> String {
        let name = replica.name
        var container = replica.current
        let digest = image?["Id"].string
        let owner = try await namespaceContainerID(for: service)
        func matches(_ current: JSON) -> Bool {
            current["Config"]["Labels"][hashLabel].string == expectedHash
                && current["Config"]["Labels"][internalNetworksLabel].string == internalIDs
                && composeImageMatchesContainer(image, container: current)
                && (owner == nil || composeNamespaceOwner(current) == owner)
        }
        func checkCurrentGrants() throws {
            if !service.fileGrants.isEmpty, try configHash(service) != expectedHash {
                throw conflict("file grants for \(service.name) changed during reconciliation; retry up")
            }
        }
        var next = replica.staged
        if let pending = next, !matches(pending) {
            if container == nil {
                // A prior replacement reached removal. Retain its mount references while staging the next image.
                _ = try await request(
                    "/containers/" + pending["Id"].string + "/rename?name=" + name,
                    method: "POST")
                container = pending
            } else {
                try await removeContainer(pending)
            }
            next = nil
        }
        let id: String
        if let container, !forceRecreate, matches(container) {
            if let next { try await removeContainer(next) }
            id = container["Id"].string
        } else {
            let replacement = container != nil || next != nil
            if let next {
                id = next["Id"].string
            } else {
                var createName = replacement ? name + "-next" : name
                if project.usesEnginePod, let container {
                    createName = String(container["Id"].string.prefix(12)) + "_" + name
                }
                id = try await create(
                    service, index: replica.index, named: createName,
                    replacing: container, image: image, configHash: expectedHash,
                    networks: networks, volumes: volumes, internalIDs: internalIDs, followers: followers)
                if replacement, let digest,
                    try await request("/containers/\(id)/json")["Image"].string != digest
                {
                    throw conflict("image for \(service.name) changed during recreation; retry up")
                }
            }
            // The gateway may have spent time creating this stage. Leave the current
            // service in place if its replacement's file grants no longer match.
            // The staged container retains its mounts if the CLI exits between remove and rename.
            if replacement {
                try checkCurrentGrants()
                try await beforeReplacing()
            }
            if let container {
                try checkCurrentGrants()
                try await removeContainer(container)
            }
            if replacement {
                _ = try await request("/containers/\(id)/rename?name=" + name, method: "POST")
            }
        }
        guard !id.isEmpty else { throw APIError(502, "missing container ID for \(service.name)") }
        // A concurrent external start can return 304. Ask the gateway even for a previously
        // inspected running container, so state changes during dependency waits are respected.
        try checkCurrentGrants()
        try await startContainer(id, service: service)
        return id
    }

    private func namespaceContainerID(for service: ComposeService) async throws -> String? {
        guard let name = service.namespaceOwner else { return nil }
        guard let provider = project.services.first(where: { $0.name == name }),
            let owner = try await ownedContainer(provider.containerName, service: provider, index: 1)
        else { throw missing("Compose network namespace owner", name) }
        return owner["Id"].string
    }

    private func create(
        _ service: ComposeService, index: Int?, named name: String, replacing old: JSON?, image: JSON?,
        configHash: String?, networks: [String: String], volumes: [String: String], internalIDs: String = "",
        oneOffConfig: JSON? = nil, followers: [String] = []
    ) async throws -> String {
        var config = oneOffConfig ?? service.containerConfig(index: index ?? -1)
        if let owner = try await namespaceContainerID(for: service) {
            // Resolve the runtime identity after hashing the stable Compose service declaration.
            config["HostConfig"]["NetworkMode"] = .string("container:" + owner)
        }
        config["Labels"][projectLabel] = .string(project.name)
        config["Labels"][serviceLabel] = .string(service.name)
        if let index, let configHash {
            config["Labels"][composeReplicaLabel] = .string(String(index))
            if !internalIDs.isEmpty { config["Labels"][internalNetworksLabel] = .string(internalIDs) }
            if service.containerName != "\(project.name)-\(service.name)-1" {
                config["Labels"][containerNameLabel] = .string(service.containerName)
            }
            config["Labels"][hashLabel] = .string(configHash)
            if project.usesEnginePod {
                config["Labels"]["com.dockair.compose.backend"] = "engine-pod"
                config["Labels"]["com.docker.compose.project"] = .string(project.name)
                config["Labels"]["com.docker.compose.service"] = .string(service.name)
                config["Labels"]["com.docker.compose.container-number"] = .string(String(index))
                config["Labels"]["com.docker.compose.config-hash"] = .string(configHash)
                if old != nil { config["Labels"]["com.docker.compose.replace"] = .string(service.containerName) }
            }
        }
        for name in config["NetworkingConfig"]["EndpointsConfig"].object.keys {
            guard let id = networks[name] else { throw conflict("missing project network \(name)") }
            config["NetworkingConfig"]["EndpointsConfig"][name]["NetworkID"] = .string(id)
        }
        var path = "/containers/create?dockairManifest=1&name=" + name
        if old != nil && project.usesEnginePod {
            for id in followers.sorted() { path += "&dockair-recreate-follower=" + id }
        }
        if !service.platform.isEmpty { path += "&platform=" + service.platform }
        let sources = Set(
            config["HostConfig"]["Mounts"].array.filter { $0["Type"] == "volume" }.compactMap {
                $0["Source"].optionalString
            })
        for name in sources.sorted() {
            guard let instance = volumes[name] else { throw conflict("missing project volume \(name)") }
            path += "&dockair-volume-instance=\(name):\(instance)"
        }
        if let old, let image {
            try await inheritImageVolumes(from: old, image: image, config: &config)
            path += "&dockair-inherit-from=" + old["Id"].string
        }
        let created = try await request(path, method: "POST", body: config)
        let id = created["Id"].string
        guard !id.isEmpty else { throw APIError(502, "missing container ID for \(service.name)") }
        // Docker Compose reports create warnings, such as settings DockAir accepts but cannot apply.
        for warning in created["Warnings"].strings {
            FileHandle.standardError.write(Data("Warning: service \(service.name): \(warning)\n".utf8))
        }
        return id
    }

    /// Finish image resolution before creating resources or taking down a working service.
    func prepareImages(
        existing: [String: [JSON?]], mode: ComposeBuildMode, buildsOnly: Bool = false,
        services: [ComposeService]? = nil, rebuilding: Set<String> = [],
        runDocker: (@Sendable ([String], Data?) async throws -> Void)? = nil
    ) async throws -> [String: JSON] {
        let docker = runDocker ?? self.docker(_:input:)
        let selected = services ?? project.services
        let available = project.services + project.buildProviders
        let graph = try ComposeBuildGraph(services: available, selecting: buildsOnly ? selected : available)
        let outputs = graph.outputs
        let groups = try Dictionary(grouping: selected) { service in
            let image = try canonicalImageReference(service.image)
            return outputs.owner[image] ?? image
        }
        var images: [String: JSON] = [:]
        var builds = Set<String>()
        var builtImages: [(path: String, services: [ComposeService])] = []
        for key in groups.keys.sorted() {
            guard let members = groups[key] else { continue }
            let target = outputs.targets[key]
            if buildsOnly {
                if target != nil { builds.insert(key) }
                continue
            }
            let watchedBuild = members.contains { rebuilding.contains($0.name) }
            let canBuild = target != nil && mode != .never && (rebuilding.isEmpty || watchedBuild)
            var needsBuild =
                canBuild
                && (mode == .always || watchedBuild || members.contains { $0.pullPolicy == .build })
            let refs = try Dictionary(grouping: members) { try canonicalImageReference($0.image) }
            // An absent local output alias can require the build even when the primary image is cached or pullable.
            let references = refs.keys.sorted { first, second in
                let firstIsPrimary = target?.primaryImages.contains(first) == true
                let secondIsPrimary = target?.primaryImages.contains(second) == true
                return firstIsPrimary == secondIsPrimary ? first < second : secondIsPrimary
            }
            var required: [(path: String, services: [ComposeService])] = []
            for ref in references {
                let platforms = Dictionary(grouping: refs[ref] ?? [], by: \.platform)
                for platform in platforms.keys.sorted() {
                    guard let services = platforms[platform], let service = services.first else { continue }
                    let path =
                        "/images/" + service.image + "/json?dockairManifest=1"
                        + (platform.isEmpty ? "" : "&platform=" + platform)
                    required.append((path, services))
                    if needsBuild { continue }
                    var image = try await request(path, allowMissing: true)
                    let forcePull = services.contains { $0.pullPolicy.requiresRefresh(image) }
                    // An unchanged container can still run after its image tag was removed.
                    // A new or reconfigured service needs the image before we retire anything.
                    if image == .null, target == nil, !forcePull,
                        try services.allSatisfy({ member in
                            guard let copies = existing[member.name], !copies.isEmpty else { return false }
                            let hash = try configHash(member)
                            return copies.allSatisfy { $0?["Config"]["Labels"][hashLabel].string == hash }
                        })
                    {
                        continue
                    }
                    let alias = target.map { !$0.primaryImages.contains(ref) } ?? false
                    if canBuild && alias && image == .null && !forcePull {
                        needsBuild = true
                        continue
                    }
                    let mayPull = services.contains {
                        $0.hasExplicitImage && $0.pullPolicy != .build && $0.pullPolicy != .never
                    }
                    if mayPull && (image == .null || forcePull) {
                        var arguments = ["pull", "--quiet"]
                        if !platform.isEmpty { arguments += ["--platform", platform] }
                        do {
                            try await docker(arguments + [service.image], nil)
                            image = try await request(path)
                        } catch let error as CommandError {
                            guard canBuild else { throw error }
                            needsBuild = true
                            continue
                        }
                    }
                    if image == .null {
                        if canBuild {
                            needsBuild = true
                            continue
                        }
                        if !alias && target != nil && mode == .never {
                            throw missing("cached image (--no-build)", service.image)
                        }
                        if services.allSatisfy({ $0.pullPolicy == .never }) {
                            throw missing("cached image (Compose pull_policy is never)", service.image)
                        }
                        throw missing(
                            "cached image for \(platform.isEmpty ? "the host platform" : platform)", service.image)
                    }
                    for member in services { images[member.name] = image }
                }
            }
            if needsBuild {
                builds.insert(key)
            }
            // A linked consumer's solve also exports its producer. Refresh that producer's
            // runtime identity even if its own service initially had a cached image.
            if target != nil { builtImages.append(contentsOf: required) }
        }
        if !builds.isEmpty {
            try await graph.execute(builds, builder: builder, docker: docker)
            for (path, services) in builtImages {
                let image = try await request(path)
                for member in services { images[member.name] = image }
            }
        }
        return images
    }

    func docker(_ arguments: [String]) async throws {
        try await docker(arguments, input: nil)
    }

    func docker(_ arguments: [String], input: Data?) async throws {
        let runner = ProcessRunner(binary: "docker", environment: ProcessInfo.processInfo.environment)
        // A seekable, anonymous file handles large recipes without blocking on a pipe before the child reads.
        let temporary = input.flatMap { _ in tmpfile() }
        defer { if let temporary { fclose(temporary) } }
        var stdin: FileHandle?
        if let input {
            guard let temporary else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let file = FileHandle(fileDescriptor: fileno(temporary), closeOnDealloc: false)
            try file.write(contentsOf: input)
            try file.seek(toOffset: 0)
            stdin = file
        }
        let code = try await runner.stream(["--host", "unix://" + socket] + arguments, stdin: stdin) { stream, data in
            try (stream == 1 ? FileHandle.standardOutput : FileHandle.standardError).write(contentsOf: data)
        }
        guard code == 0 else {
            throw CommandError(code: code, description: "docker \(arguments[0]) exited with status \(code)")
        }
    }

    struct Replica {
        let index: Int
        let name: String
        var current: JSON?
        var staged: JSON?
        var containers: [JSON] { [staged, current].compactMap { $0 } }
    }

    private func ownedContainer(_ name: String, service: ComposeService, index: Int) async throws -> JSON? {
        let container = try await request("/containers/\(name)/json", allowMissing: true)
        guard container != .null else { return nil }
        let labels = container["Config"]["Labels"]
        guard container["Name"].string == "/" + name, labels[projectLabel].string == project.name,
            matchesBackend(labels),
            labels[serviceLabel].string == service.name, !isComposeOneOff(labels),
            try composeReplicaIndex(labels) == index,
            !container["Id"].string.isEmpty
        else { throw conflict("container \(name) belongs to another project or orchestrator") }
        return container
    }

    /// Discover surplus and staged replicas from their ownership labels, even after a scale override expires.
    /// Check the occupied names against the requested ranges without enumerating non-existent containers.
    func replicas(for services: [ComposeService]) async throws -> [String: [Replica]] {
        try await replicas(for: services, records: request("/containers/json?all=1").array)
    }

    private func replicas(for services: [ComposeService], records: [JSON]) async throws -> [String: [Replica]] {
        let selected = Dictionary(uniqueKeysWithValues: services.map { ($0.name, $0) })
        var occupied: [String: String] = [:]
        var observed: [String: Set<Int>] = [:]
        var podStages: [String: String] = [:]
        for record in records {
            let names = record["Names"].strings
            for name in names { occupied[name.lowercased()] = name }
            let labels = record["Labels"]
            if project.usesEnginePod, labels["com.docker.compose.project"] == .string(project.name),
                labels[projectLabel] != .string(project.name)
            {
                throw conflict("project " + project.name + " is already managed by another Compose client")
            }
            if labels[projectLabel].string == project.name && !matchesBackend(labels) {
                throw conflict(
                    "project " + project.name
                        + " has containers on a different backend; use its original gateway to bring it down")
            }
            guard labels[projectLabel].string == project.name, !isComposeOneOff(labels),
                let service = selected[labels[serviceLabel].string]
            else { continue }
            let index = try composeReplicaIndex(labels)
            let original = labels[containerNameLabel].optionalString ?? "\(project.name)-\(service.name)-1"
            guard original == service.containerName else {
                throw conflict(
                    "service \(service.name) already uses container_name \(original); "
                        + "run down with its original configuration before changing container_name to \(service.containerName)"
                )
            }
            let name = service.instanceName(index)
            if project.usesEnginePod, names.count == 1, let stage = names.first,
                composePodStage(stage, for: name, labels: labels)
            {
                guard podStages.updateValue(String(stage.dropFirst()), forKey: name) == nil else {
                    throw conflict("multiple pending replacements for " + name)
                }
                observed[service.name, default: []].insert(index)
                continue
            }
            guard !(service.hasCustomContainerName && index != 1),
                names == ["/" + name] || names == ["/" + name + "-next"]
            else {
                throw conflict(
                    "service \(service.name) was renamed to \(names.joined(separator: ", ")); restore \(name) first")
            }
            observed[service.name, default: []].insert(index)
        }

        var inventory: [String: [Replica]] = [:]
        for service in services {
            // Validate canonical and staged names held by other projects before the first mutation.
            var indices = observed[service.name, default: []]
            if service.hasCustomContainerName {
                for requested in ["/" + service.containerName, "/" + service.containerName + "-next"] {
                    if let actual = occupied[requested.lowercased()] {
                        guard actual == requested else {
                            throw conflict("container name \(requested) conflicts with \(actual)")
                        }
                        indices.insert(1)
                    }
                }
            } else {
                let prefix = "/\(project.name)-\(service.name)-".lowercased()
                for (folded, actual) in occupied where folded.hasPrefix(prefix) {
                    var suffix = folded.dropFirst(prefix.count)
                    let staged = suffix.hasSuffix("-next")
                    if staged { suffix = suffix.dropLast(5) }
                    if let index = Int(suffix), index >= 1, index <= service.replicas, String(index) == suffix {
                        let requested = "/" + service.instanceName(index) + (staged ? "-next" : "")
                        guard actual == requested else {
                            throw conflict("container name \(requested) conflicts with \(actual)")
                        }
                        indices.insert(index)
                    }
                }
            }
            for index in indices.sorted() {
                let name = service.instanceName(index)
                let current = try await ownedContainer(name, service: service, index: index)
                let staged: JSON?
                if project.usesEnginePod {
                    if let stage = podStages[name] {
                        staged = try await ownedContainer(stage, service: service, index: index)
                    } else {
                        staged = nil
                    }
                } else {
                    staged = try await ownedContainer(name + "-next", service: service, index: index)
                }
                if current != nil || staged != nil {
                    inventory[service.name, default: []].append(
                        Replica(index: index, name: name, current: current, staged: staged))
                }
            }
        }
        return inventory
    }

    private func matchesBackend(_ labels: JSON) -> Bool {
        (labels["com.dockair.compose.backend"] == "engine-pod") == project.usesEnginePod
    }

    private func orphanContainers(in records: [JSON]) async throws -> [JSON] {
        var orphans: [(container: JSON, staged: Bool)] = []
        for record in records {
            let labels = record["Labels"]
            let service = labels[serviceLabel].string
            guard labels[projectLabel] == .string(project.name), !isComposeOneOff(labels),
                !project.declaredServiceNames.contains(service)
            else { continue }
            let id = record["Id"].string
            let index = try composeReplicaIndex(labels)
            try checkName(service, limit: nil)
            let custom = labels[containerNameLabel].optionalString
            let name = custom ?? "\(project.name)-\(service)-\(index)"
            try checkName(name, limit: nil)
            guard custom == nil || index == 1, composeHexIdentifier(id, length: 64),
                composeHexIdentifier(labels[hashLabel].string, length: 64),
                labels["com.dockair.compose.backend"] == (project.usesEnginePod ? "engine-pod" : .null),
                let listed = record["Names"].strings.first, record["Names"].strings.count == 1,
                listed == "/" + name || (!project.usesEnginePod && listed == "/" + name + "-next")
                    || (project.usesEnginePod && composePodStage(listed, for: name, labels: labels))
            else { throw conflict("could not establish ownership of orphan service " + service) }
            let container = try await request("/containers/" + id + "/json", allowMissing: true)
            if container == .null { continue }
            guard container["Id"] == .string(id), container["Name"] == .string(listed),
                container["Config"]["Labels"] == labels
            else { throw conflict("orphan service " + service + " changed during project teardown") }
            orphans.append((container, listed != "/" + name))
        }
        // Discard a staged replacement before the registered service. The live follower
        // can then be detached without leaving its slot reserved for a successor.
        return orphans.sorted { lhs, rhs in
            lhs.staged == rhs.staged ? lhs.container["Name"].string < rhs.container["Name"].string : lhs.staged
        }.map(\.container)
    }

    public func listContainers(all: Bool) async throws -> [(name: String, service: String, id: String, status: String)]
    {
        let inventory = try await replicas(for: project.services)
        return project.services.flatMap { service in
            inventory[service.name, default: []].flatMap(\.containers).compactMap { container in
                guard all || container["State"]["Running"].bool else { return nil }
                return (
                    String(container["Name"].string.dropFirst()), service.name, container["Id"].string,
                    container["State"]["Status"].string
                )
            }
        }
    }

    /// Exec targets the inspected ID so a concurrent recreation cannot redirect a command to its successor.
    public func runningContainerID(for serviceName: String, index: Int = 1) async throws -> String {
        guard let service = project.services.first(where: { $0.name == serviceName }) else {
            throw invalid("unknown Compose service \(serviceName)")
        }
        guard index > 0, !service.hasCustomContainerName || index == 1 else {
            throw invalid("invalid replica index \(index) for service \(serviceName)")
        }
        guard let container = try await ownedContainer(service.instanceName(index), service: service, index: index),
            container["State"]["Running"].bool
        else { throw conflict("service \(serviceName) replica \(index) is not running") }
        return container["Id"].string
    }

    func runningWatchContainers(_ service: ComposeService) async throws -> [String] {
        let instances = try await replicas(for: [service])[service.name, default: []]
        guard !instances.isEmpty else { return [] }
        let hash = try configHash(service)
        return try instances.map { replica in
            guard replica.staged == nil, let current = replica.current, current["State"]["Running"].bool else {
                throw conflict("watch needs the running service \(replica.name)")
            }
            guard current["Config"]["Labels"][hashLabel].string == hash else {
                throw conflict("watch configuration differs from running service \(replica.name)")
            }
            return current["Id"].string
        }
    }

    func runningWatchContainer(_ service: ComposeService) async throws -> String {
        guard let first = try await runningWatchContainers(service).first else {
            throw conflict("watch needs the running service \(service.containerName)")
        }
        return first
    }

    private func startContainer(_ id: String, service: ComposeService) async throws {
        do {
            _ = try await request("/containers/\(id)/start", method: "POST")
        } catch let error as APIError where error.status == 304 {
            return
        }
        try await runHooks(service.postStart, service: service.name, container: id)
    }

    // Explicit stop/down hooks precede the stop. The up planner's replacement and
    // scale-down operations use plain Engine stops, as in Compose 5.8.
    private func preStop(_ container: JSON, service: ComposeService) async throws {
        guard !service.preStop.isEmpty else { return }
        let id = container["Id"].string
        let path = "/containers/\(id)/json"
        guard try await request(path, allowMissing: true)["State"]["Running"].bool else { return }
        do {
            try await runHooks(service.preStop, service: service.name, container: id)
        } catch {
            // A short-lived container may have stopped independently before exec could attach.
            try Task.checkCancellation()
            if try await request(path, allowMissing: true)["State"]["Running"].bool { throw error }
        }
    }

    private func stopContainer(_ id: String) async throws {
        _ = try await request("/containers/\(id)/stop", method: "POST", allowMissing: true, allowUnchanged: true)
    }

    private func removeContainer(_ container: JSON, volumes: Bool = false) async throws {
        let path = "/containers/" + container["Id"].string
        var query = volumes ? "?v=1" : ""
        if volumes {
            let mounted = Set(container["Mounts"].array.map { $0["Name"].string })
            for name in project.externalVolumes.intersection(mounted).sorted() {
                query += "&dockair-keep-volume=" + name
            }
        }
        try await stopContainer(container["Id"].string)
        _ = try await request(path + query, method: "DELETE", allowMissing: true)
    }

    /// Preserve data in Dockerfile VOLUME paths still declared by the new image.
    private func inheritImageVolumes(from container: JSON, image: JSON, config: inout JSON) async throws {
        let declared = image["Config"]["Volumes"].object.keys
        var mounts = config["HostConfig"]["Mounts"].array
        let supplied = Set(mounts.map { $0["Target"].string })
        for old in container["Mounts"].array where old["Type"] == "volume" {
            let target = old["Destination"].string
            guard declared.contains(target), !supplied.contains(target) else { continue }
            let name = old["Name"].string
            let volume = try await request("/volumes/" + name)
            guard volume["Labels"].object[anonymousVolumeLabel] != nil else { continue }
            mounts.append([
                "Type": "volume", "Source": .string(name), "Target": .string(target),
                "ReadOnly": .bool(!old["RW"].bool),
            ])
        }
        if !mounts.isEmpty { config["HostConfig"]["Mounts"] = .array(mounts) }
    }

    private func volumeInstance(_ volume: JSON, key: String, name: String, expected: ComposeVolumeOptions?) throws
        -> String
    {
        let labels = volume["Labels"]
        let token = labels[composeVolumeInstanceLabel].string
        guard volume["Name"].string == name, volume["Driver"] == "local", labels[projectLabel].string == project.name,
            matchesBackend(labels), labels[volumeLabel].string == key, token.utf8.count == 64,
            token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw conflict("volume \(name) belongs to another project or orchestrator") }
        // Old projects always declared automatic backing; their physical Options may now show an
        // automatically selected ext4 disk. Compare the declaration separately from that decision.
        if let expected {
            try checkResourceLabels(volume, expected: project.volumeLabels[key, default: [:]], kind: "volume")
            guard labels[volumeOptionsLabel].string == expected.identity,
                try expected.identity.isEmpty || ComposeVolumeOptions(volume["Options"]).identity == expected.identity
            else { throw conflict("volume \(name) driver options have changed; the existing volume was preserved") }
        }
        return token
    }

    private func checkResourceLabels(_ resource: JSON, expected: [String: String], kind: String) throws {
        let userLabels = resource["Labels"].stringMap.filter {
            !$0.key.hasPrefix("com.dockair.compose.")
                && !(project.usesEnginePod && $0.key.hasPrefix("com.docker.compose."))
        }
        guard userLabels == expected else {
            throw conflict("\(kind) \(resource["Name"].string) labels have changed; the existing \(kind) was preserved")
        }
    }

    private func configHash(_ service: ComposeService) throws -> String {
        var config = service.config
        if !service.labelFiles.isEmpty { config["ComposeLabelFiles"] = .strings(service.labelFiles) }
        if !service.postStart.isEmpty { config["ComposePostStart"] = .array(service.postStart.map(\.config)) }
        if !service.preStop.isEmpty { config["ComposePreStop"] = .array(service.preStop.map(\.config)) }
        if !service.platform.isEmpty { config["Platform"] = .string(service.platform) }
        // A running file bind pins its inode. Recreate it on the next up after a host
        // atomic replacement, while an in-place edit stays visible in the existing bind.
        for grant in service.fileGrants {
            config["ComposeFileGrantIDs"][grant.source] = .string(try grant.fileIdentity())
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(config)).map { String(format: "%02x", $0) }.joined()
    }

    // Compose shares a wait for the same service and condition across the selected consumers.
    private func requiredConditions(_ services: [ComposeService]) -> [String: Set<ComposeDependencyCondition>] {
        var conditions: [String: Set<ComposeDependencyCondition>] = [:]
        for service in services {
            for (name, edge) in service.dependencyRules where edge.required {
                conditions[name, default: []].insert(edge.condition)
            }
        }
        return conditions
    }

    private func awaitDependencies(
        of service: ComposeService, ids: [String: [String]], requiredWaits: [String: Set<ComposeDependencyCondition>],
        scope: Set<String>? = nil, timeout: Int64 = 120
    ) async throws {
        for (name, edge) in service.dependencyRules.sorted(by: { $0.key < $1.key }) {
            if let scope, !scope.contains(name) { continue }
            let required = edge.required || requiredWaits[name]?.contains(edge.condition) == true
            let consumer = required ? nil : service.name
            guard let instances = ids[name] else {
                // Full normalization retains disabled profile edges; targeted normalization can omit them.
                if !edge.required && !project.services.contains(where: { $0.name == name }) { continue }
                try unavailableDependency(
                    invalid("dependency \(name) was not started"), name: name, optionalFor: consumer)
                continue
            }
            try await awaitServices(
                name, ids: instances, condition: edge.condition, optionalFor: consumer,
                deadline: timeout > 0 ? .now() + .seconds(timeout) : .distantFuture,
                timeoutMessage: "timeout waiting for dependencies")
        }
    }

    func unavailableDependency(_ reason: APIError, name: String, optionalFor consumer: String?) throws {
        try Task.checkCancellation()
        guard let consumer else { throw reason }
        let warning = "Warning: optional dependency \(name) for \(consumer): \(reason.message)\n"
        FileHandle.standardError.write(Data(warning.utf8))
    }

    private func awaitProject(_ services: [ComposeService], ids: [String: [String]], timeout: Int64) async throws {
        let jobs = Set(services.flatMap { $0.dependencyRules.filter { $0.value.condition == .completed }.keys })
        let deadline: NIODeadline = timeout > 0 ? .now() + .seconds(timeout) : .distantFuture
        // Readiness runs after startup. All services share this window, including replicas.
        try await withThrowingDiscardingTaskGroup { group in
            for service in services {
                guard let instances = ids[service.name] else {
                    throw missing("existing Compose service container", service.containerName)
                }
                group.addTask {
                    try await awaitServices(
                        service.name, ids: instances, condition: jobs.contains(service.name) ? .completed : nil,
                        deadline: deadline,
                        timeoutMessage: "application not healthy after \(composeWaitDuration(timeout))")
                }
            }
        }
    }

    func awaitServices(
        _ name: String, ids: [String], condition: ComposeDependencyCondition?, optionalFor consumer: String? = nil,
        deadline: NIODeadline = .now() + .seconds(120), timeoutMessage: String? = nil
    ) async throws {
        // A successful start request in dependency order satisfies service_started, even for a fast-exiting job.
        guard condition != .started, !ids.isEmpty else { return }
        func unavailable(_ reason: APIError) throws {
            try unavailableDependency(reason, name: name, optionalFor: consumer)
        }
        polling: while NIODeadline.now() < deadline {
            var ready = condition != .completed
            for id in ids {
                // An inspect failure is an engine error even when the edge is optional.
                let container: JSON
                do {
                    container = try await request("/containers/\(id)/json", deadline: deadline)
                } catch  where NIODeadline.now() >= deadline { break polling }
                guard NIODeadline.now() < deadline else { break polling }
                let state = container["State"]
                guard !state["Status"].string.isEmpty, case .bool = state["Running"] else {
                    throw APIError(502, "missing container state for service \(name)")
                }
                if condition == .completed {
                    // Compose uses the first observed exit. Other replicas can still be running.
                    guard state["Status"].string == "exited" else { continue }
                    guard case .integer(let code) = state["ExitCode"] else {
                        throw APIError(502, "service \(name) exited without an exit code")
                    }
                    if code == 0 { return }
                    if code > 0 { return try unavailable(conflict("service \(name) exited with code \(code)")) }
                    // A native stop can precede observation of the process exit code.
                    continue
                }
                guard state["Running"].bool else {
                    return try unavailable(
                        conflict("service \(name) is \(state["Status"].string), exit code \(state["ExitCode"].int)"))
                }
                let health = state["Health"]["Status"].string
                let test = container["Config"]["Healthcheck"]["Test"].strings
                let hasHealthcheck = !test.isEmpty && test.first != "NONE"
                if health == "healthy" || (condition == nil && !hasHealthcheck) { continue }
                guard hasHealthcheck else { return try unavailable(invalid("service \(name) has no healthcheck")) }
                if health == "unhealthy" { return try unavailable(conflict("service \(name) is unhealthy")) }
                ready = false
                break
            }
            if ready { return }
            try await Task.sleep(for: .nanoseconds(min(250_000_000, max(0, (deadline - .now()).nanoseconds))))
        }
        return try unavailable(APIError(504, timeoutMessage ?? "timed out waiting for service \(name)"))
    }

    func request(
        _ path: String, method: String = "GET", body: JSON? = nil, allowMissing: Bool = false,
        allowUnchanged: Bool = false, deadline: NIODeadline = .distantFuture
    ) async throws -> JSON {
        try Task.checkCancellation()
        var destination = path
        if project.usesEnginePod
            && (["/networks/create", "/volumes/create", "/containers/create"].contains(
                path.components(separatedBy: "?")[0]) || (method == "DELETE" && path.hasPrefix("/volumes/")))
        {
            destination += (path.contains("?") ? "&" : "?") + "dockair-engine-pod=" + project.name
        }
        let reply = try await requestDaemon(
            socket: socket, method: method, path: destination, json: body,
            timeoutSeconds: project.usesEnginePod ? 650 : 180, deadline: deadline)
        if allowMissing && reply.status == 404 || allowUnchanged && reply.status == 304 { return .null }
        guard (200..<300).contains(reply.status) else {
            let message =
                (try? JSON.decode(reply.body)["message"].string) ?? String(decoding: reply.body, as: UTF8.self)
            throw APIError(reply.status, "\(method) \(path): \(message)")
        }
        return reply.body.isEmpty ? .null : try JSON.decode(reply.body)
    }
}

private let composeReplicaLabel = "com.dockair.compose.replica"

private func composeWaitDuration(_ seconds: Int64) -> String {
    let hours = seconds >= 3600 ? "\(seconds / 3600)h" : ""
    let minutes = seconds >= 60 ? "\((seconds / 60) % 60)m" : ""
    return "\(hours)\(minutes)\(seconds % 60)s"
}

private func composeHexIdentifier(_ value: String, length: Int) -> Bool {
    value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

private func composePodStage(_ listedName: String, for name: String, labels: JSON) -> Bool {
    listedName.hasPrefix("/") && listedName.hasSuffix("_" + name) && listedName.utf8.count == name.utf8.count + 14
        && composeHexIdentifier(String(listedName.dropFirst().prefix(12)), length: 12)
        && labels["com.docker.compose.replace"] == .string(name)
}

private func composeNamespaceOwner(_ container: JSON) -> String? {
    let mode = container["HostConfig"]["NetworkMode"].string
    return mode.hasPrefix("container:") ? String(mode.dropFirst("container:".count)) : nil
}

/// The YAML may no longer describe a removed service's namespace dependency.
/// Keep the model's reverse order wherever the inspected containers allow it.
private func composeTeardownOrder(_ targets: [JSON]) throws -> [JSON] {
    var followers: [String: [JSON]] = [:]
    for target in targets {
        if let owner = composeNamespaceOwner(target) { followers[owner, default: []].append(target) }
    }
    var visiting: Set<String> = []
    var removed: Set<String> = []
    var ordered: [JSON] = []
    func append(_ target: JSON) throws {
        let id = target["Id"].string
        if removed.contains(id) { return }
        guard visiting.insert(id).inserted else { throw conflict("cyclic container namespace dependency") }
        for follower in followers[id, default: []] { try append(follower) }
        visiting.remove(id)
        removed.insert(id)
        ordered.append(target)
    }
    for target in targets { try append(target) }
    return ordered
}

func isComposeOneOff(_ labels: JSON) -> Bool {
    labels["com.docker.compose.oneoff"].string.lowercased() == "true"
}

func composeReplicaIndex(_ labels: JSON) throws -> Int {
    let value = labels[composeReplicaLabel]
    if value == .null { return 1 }  // Older singleton containers have no replica label.
    guard let raw = value.optionalString, let index = Int(raw), index > 0, String(index) == raw else {
        throw conflict("invalid Compose replica index")
    }
    return index
}

let composeVolumeInstanceLabel = "com.dockair.compose.volume-instance"

/// An older gateway ignores unknown DELETE query parameters. Check every candidate before
/// stopping the first workload, including a project that reclassified an anonymous volume.
func checkComposeExternalTeardown(status: JSON, external: Set<String>, containers: [JSON]) throws {
    guard !external.isEmpty, !status["composeExternalVolumeProtection"].bool else { return }
    for container in containers
    where container["Mounts"].array.contains(where: { external.contains($0["Name"].string) }) {
        throw unsupported("external volume protection requires an updated DockAir gateway")
    }
}

/// A staged service re-attaches its old anonymous disk by name. Keep its removal semantics
/// only for the same project, service, source and target while the old record is still present.
func composeInheritedMounts(_ request: Request, config: JSON, snapshot: Snapshot) throws -> [String: String] {
    guard let ids = request.query["dockair-inherit-from"] else { return [:] }
    guard ids.count == 1, let id = ids.first, let old = snapshot.containers[id] else {
        throw conflict("source container changed during Compose recreation")
    }
    for key in ["com.dockair.compose.project", "com.dockair.compose.service"] {
        let label = old.config["Labels"][key].string
        guard !label.isEmpty, label == config["Labels"][key].string else {
            throw conflict("source container belongs to a different Compose project or service")
        }
    }
    guard !isComposeOneOff(old.config["Labels"]), !isComposeOneOff(config["Labels"]),
        try composeReplicaIndex(old.config["Labels"]) == composeReplicaIndex(config["Labels"])
    else {
        throw conflict("source container belongs to a different Compose replica")
    }
    var mounts: [String: String] = [:]
    // An explicitly named volume retains named-volume cleanup semantics if a user elects
    // to keep a formerly anonymous volume in the updated project.
    let named = Set((request.query["dockair-volume-instance"] ?? []).compactMap { $0.split(separator: ":").first })
    for mount in old.mounts where mount.anonymous && !named.contains(Substring(mount.name)) {
        mounts[mount.destination] = mount.name
    }
    return mounts
}

extension Store {
    /// The broker's per-volume directory survives automatic ext4 selection and gateway restarts.
    /// Its filesystem identity also covers volumes created by older versions, without changing
    /// their labels or adopting ownership. A same-name replacement gets a new directory identity.
    func externalVolumeInstance(_ name: String) throws -> String {
        try checkName(name, limit: volumeNameLimit)
        var info = stat()
        guard lstat(directory + "/volumes/" + name, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == getuid()
        else { throw conflict("external volume \(name) has no owned backing directory") }
        let identity = "\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
        return "external-" + SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Checked inside the Engine mutation gate, before a named volume can be mounted or removed.
    func checkComposeVolumeInstances(_ request: Request, deleting: String? = nil) throws {
        guard let values = request.query["dockair-volume-instance"] else { return }
        let state = snapshot()
        for value in values {
            let parts = value.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
                deleting == nil || String(parts[0]) == deleting
            else { throw invalid("invalid Compose volume precondition") }
            let name = String(parts[0])
            let token = String(parts[1])
            let pod = state.enginePodVolumes[name]
            let selected = request.query["dockair-engine-pod"]?.first
            let volume =
                selected != nil && pod?["Labels"]["com.docker.compose.project"].optionalString == selected
                ? pod : state.volumes[name]
            guard let volume else {
                throw conflict("Compose volume \(name) is missing or has been replaced")
            }
            let current: String
            if token.hasPrefix("external-") {
                guard deleting == nil else {
                    throw invalid("an external Compose volume cannot be deleted with an attachment token")
                }
                current = try externalVolumeInstance(name)
            } else {
                current = volume["Labels"][composeVolumeInstanceLabel].string
            }
            guard current == token else { throw conflict("Compose volume \(name) is missing or has been replaced") }
        }
    }
}
