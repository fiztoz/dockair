import Foundation

public actor Gateway {
    let store: Store
    let runtime: any ContainerRuntime
    let buildRunner: ProcessRunner
    let mutations = MutationGate()
    let observedExits = ExitObservations()
    let buildKitExports = BuildKitExports()
    let buildKitImages = BuildKitImages()
    let buildKitSolves = BuildKitSolveOrder()
    let buildKitCapacity = BuildKitCapacity()
    let buildKitStarter = BuildKitStarter()
    var execs: [String: ExecSession] = [:]
    var monitors: [String: Task<Void, Never>] = [:]
    var monitorRunIDs: [String: String] = [:]
    var monitorStarts: [String: String] = [:]
    var reconciliationTask: Task<Void, Never>?
    var closing = false
    var startupSupervision: Set<String>?
    var restartDeadlines: [String: Date] = [:]
    var restartBackoff: [String: TimeInterval] = [:]
    var healthTasks: [String: Task<Void, Never>] = [:]
    var healthStates: [String: HealthState] = [:]
    var podHealthIDs = Set<String>()
    var dnsRetryAfter: [String: Date] = [:]
    var dnsErrors: [String: String] = [:]
    let bridgePolicy: NetworkBridgePolicy
    var anchorDefaultNetwork: Bool { bridgePolicy == .anchored }
    let logCollector: String?
    let podHostPath: String?
    let enginePodProject: String?
    var anchorRetryAfter: Date?
    var anchorError: String?
    var anchorRetired = false
    var anchorLease: DefaultAnchorLease?
    var subscribers: [String: EventSubscriber] = [:]
    var eventHistory = EventHistory()
    var consoles: [String: ConsoleSession] = [:]
    var execTasks: [String: Task<Void, Never>] = [:]
    var shutdown: (@Sendable () async -> Void)?
    /// The socket this gateway serves, which containers reach for `/var/run/docker.sock`.
    var engineSocket: String?
    var hostDNSEndpoint: JSON = .null
    /// Container creates received, including those still waiting for the mutation gate.
    var pendingCreates = 0

    public init(
        store: Store, runtime: any ContainerRuntime, containerBinary: String = "container",
        anchorDefaultNetwork: Bool = false, logCollector: String? = nil, podHostPath: String? = nil,
        enginePodProject: String? = nil
    ) {
        self.init(
            store: store, runtime: runtime, containerBinary: containerBinary,
            bridgePolicy: anchorDefaultNetwork ? .anchored : .unanchored,
            logCollector: logCollector, podHostPath: podHostPath, enginePodProject: enginePodProject)
    }

    package init(
        store: Store, runtime: any ContainerRuntime, containerBinary: String = "container",
        bridgePolicy: NetworkBridgePolicy, logCollector: String? = nil, podHostPath: String? = nil,
        enginePodProject: String? = nil
    ) {
        self.store = store
        self.runtime = runtime
        self.buildRunner = ProcessRunner(binary: containerBinary)
        self.bridgePolicy = bridgePolicy
        self.logCollector = logCollector
        self.podHostPath = podHostPath
        self.enginePodProject = enginePodProject
    }
    public func onShutdown(_ action: @escaping @Sendable () async -> Void) { shutdown = action }
    func serving(socket: String) { engineSocket = socket }
    func servingHostDNS(_ server: HostDNSServer?) {
        hostDNSEndpoint = server.map { ["domain": .string($0.zone), "port": .integer(Int64($0.port))] } ?? .null
    }
    func closeStreams() async {
        closing = true
        await mutations.acquire()
        reconciliationTask?.cancel()
        reconciliationTask = nil
        anchorLease = nil
        let observers = Array(monitors.values)
        for observer in observers { observer.cancel() }
        monitors.removeAll()
        monitorRunIDs.removeAll()
        monitorStarts.removeAll()
        let tasks = Array(execTasks.values)
        let probes = Array(healthTasks.values)
        for probe in probes { probe.cancel() }
        healthTasks.removeAll()
        for task in tasks { task.cancel() }
        for console in consoles.values { await console.finish(preservingTerminal: true) }
        consoles.removeAll()
        for execution in execs.values { await execution.console.finish() }
        mutations.release()
        for task in tasks { await task.value }
        for probe in probes { await probe.value }
    }
    public func handle(_ request: Request) async -> Response {
        // Archive and top reads also launch guest processes. Keep container identity
        // stable until their bounded guest work has finished.
        // Match the route's split semantics, including accepted trailing/repeated slashes.
        // Request.path excludes its query, so read options never affect this classification.
        let guestRead =
            ["GET", "HEAD"].contains(request.method)
            && ["top", "changes", "archive"].contains(String(request.path.split(separator: "/").last ?? ""))
        // A registry login only checks remote credentials. A slow registry should not
        // hold the mutation gate while other clients are starting or stopping containers.
        let registryLogin =
            request.method == "POST" && request.path.hasSuffix("/auth")
            && (request.path == "/auth"
                || request.path.range(of: #"^/v[0-9]+\.[0-9]+/auth$"#, options: .regularExpression) != nil)
        let mutation =
            (request.method == "POST" && !registryLogin) || request.method == "DELETE" || request.method == "PUT"
            || guestRead
        // Counted before the gate, so a listing also waits for creates queued behind another.
        let create = request.method == "POST" && request.path.hasSuffix("/containers/create")
        if create { pendingCreates += 1 }
        defer { if create { pendingCreates -= 1 } }
        if mutation { await mutations.acquire() }
        defer { if mutation { mutations.release() } }
        if closing { return Response(503) }
        do { return try await route(request) } catch {
            let error = runtimeError(error)
            return (try? Response(error.status, json: ["message": .string(error.message)])) ?? Response(500)
        }
    }

    private func route(_ request: Request) async throws -> Response {
        var path = request.path
        var apiMinor = 45
        if let match = path.range(of: #"^/v[0-9]+\.[0-9]+/"#, options: .regularExpression) {
            let prefix = String(path[match]).dropFirst(2).dropLast()
            let version = prefix.split(separator: ".").compactMap { Int($0) }
            guard version.count == 2, version[0] == 1, (41...45).contains(version[1]) else {
                throw invalid("supported Docker API versions are 1.41–1.45")
            }
            apiMinor = version[1]
            path = "/" + path[match.upperBound...]
        }
        if let expected = request.query["dockair-engine-pod"],
            expected.count != 1 || enginePodProject == nil || expected.first != enginePodProject
        {
            throw conflict("the gateway no longer selects the requested Engine pod project")
        }
        switch request.method + " " + path {
        case "GET /_ping", "HEAD /_ping":
            return Response(200, body: Data("OK".utf8), headers: ["Content-Type": "text/plain"])
        case "GET /version":
            return try Response(json: [
                "Platform": ["Name": "DockAir"], "Version": .string(dockerEngineVersion),
                "Components": [
                    [
                        "Name": "Engine", "Version": .string(dockerEngineVersion),
                        "Details": ["ApiVersion": .string(dockerAPIVersion), "MinAPIVersion": "1.41"],
                    ],
                    [
                        "Name": "DockAir", "Version": .string(dockAirVersion),
                        "Details": ["Runtime": "Apple Container Swift/XPC 1.8.0", "Language": "Swift"],
                    ],
                ],
                "ApiVersion": .string(dockerAPIVersion), "MinAPIVersion": "1.41", "Os": "linux", "Arch": "arm64",
                "Experimental": false,
            ])
        case "GET /info": return try await info()
        case "GET /dockair/status":
            do {
                let health = try await runtime.health()
                var status: JSON = [
                    "version": .string(dockAirVersion), "apiVersion": .string(dockerAPIVersion),
                    "language": "Swift", "integration": "XPC", "runtime": "ready", "health": health,
                    "dataDir": .string(store.directory),
                    "enginePodProject": enginePodProject.map(JSON.string) ?? .null,
                    "composeEnginePodLifecycle": true,
                    "serviceDNSErrors": .strings(dnsErrors),
                    "hostDNS": hostDNSEndpoint,
                    "composeExternalVolumeProtection": true,
                    "composeInternalNetworking": true,
                    "defaultNetworkAnchor": .string(
                        anchorError ?? (anchorDefaultNetwork ? "running" : "disabled")),
                ]
                if request.flag("compose-pod-state"), let project = enginePodProject {
                    status["composeEnginePodRunning"] = .bool(try await enginePodRunning(project))
                }
                return try Response(json: status)
            } catch {
                return try Response(json: [
                    "version": .string(dockAirVersion), "runtime": "unavailable",
                    "detail": .string(String(describing: error)), "dataDir": .string(store.directory),
                ])
            }
        case "GET /dockair/host-dns":
            let result = try await hostDNSAddresses(
                service: request.value("service"), project: request.value("project"))
            return try Response(json: .array(result.map(JSON.string)))
        case "POST /dockair/stop":
            guard let shutdown else { throw unsupported("daemon shutdown in this mode") }
            Task {
                try? await Task.sleep(for: .milliseconds(150))
                await shutdown()
            }
            return try Response(json: ["message": "DockAir is stopping; containers continue running"])
        case "GET /containers/json": return try await listContainers(request)
        case "POST /containers/create": return try await createContainer(request)
        case "POST /containers/prune": return try await pruneContainers(request)
        case "GET /images/json": return try await listImages(request)
        case "POST /images/create": return try await createImage(request)
        case "POST /images/load": return try await loadImages(request)
        case "POST /images/prune": return try await pruneImages(request)
        case "GET /images/get": return try await saveImages(request, name: nil)
        case "POST /grpc": return try await dockerBuildKit(request, session: false)
        case "POST /session": return try await dockerBuildKit(request, session: true)
        case "POST /build": return try await build(request)
        case "POST /commit": return try await commitContainer(request)
        case "GET /volumes": return try listVolumes(request)
        case "POST /volumes/create": return try createVolume(request)
        case "POST /volumes/prune": return try await pruneVolumes(request, apiMinor: apiMinor)
        case "GET /networks": return try await listNetworks(request)
        case "POST /networks/create": return try await createNetwork(request)
        case "POST /networks/prune": return try await pruneNetworks(request)
        case "GET /events": return try events(request)
        case "GET /system/df": return try await systemDiskUsage(request, apiMinor: apiMinor)
        case "POST /build/prune": return try await pruneBuildCache(request)
        case "POST /auth":
            return try await dockerRegistryLogin(request)
        default: break
        }
        let parts = path.split(separator: "/").map(String.init)
        if parts.count == 3, parts[0] == "networks", request.method == "POST" {
            if parts[2] == "connect" { return try await connectContainer(request, networkRef: parts[1]) }
            if parts[2] == "disconnect" {
                throw unsupported("network disconnect; recreate the container with the required networks")
            }
        }
        if parts.count >= 2 && parts[0] == "containers" {
            if let response = try await enginePodLifecycle(request, parts: parts) { return response }
            if parts.count == 2 && request.method == "DELETE" {
                return try await deleteContainer(request, ref: parts[1])
            }
            if parts.count == 3 {
                switch request.method + " " + parts[2] {
                case "GET json": return try await inspectContainer(request, ref: parts[1])
                case "POST start", "POST stop", "POST restart", "POST kill":
                    return try await lifecycle(request, ref: parts[1], action: parts[2])
                case "POST rename": return try await renameContainer(request, ref: parts[1])
                case "POST update": return try await updateContainer(request, ref: parts[1])
                case "GET logs": return try await logs(request, ref: parts[1])
                case "GET stats": return try await containerStats(request, ref: parts[1])
                case "GET top": return try await containerTop(request, ref: parts[1])
                case "GET changes": return try await containerChanges(request, ref: parts[1])
                case "GET export": return try await exportContainer(request, ref: parts[1])
                case "POST exec": return try await execCreate(request, ref: parts[1])
                case "POST wait": return try await waitContainer(request, ref: parts[1])
                case "POST attach", "GET attach":
                    return try await attach(request, ref: parts[1])
                case "POST resize": return try await resizeContainer(request, ref: parts[1])
                case "HEAD archive", "GET archive", "PUT archive":
                    return try await containerArchive(request, ref: parts[1])
                default: break
                }
            }
        }
        if parts.count == 3 && parts[0] == "exec" {
            if request.method == "POST" && parts[2] == "start" { return try await execStart(request, id: parts[1]) }
            if request.method == "GET" && parts[2] == "json" { return try execInspect(parts[1]) }
            if request.method == "POST" && parts[2] == "resize" { return try await resizeExec(request, id: parts[1]) }
        }
        if request.method == "GET", path.hasPrefix("/distribution/"), path.hasSuffix("/json") {
            let name = String(path.dropFirst("/distribution/".count).dropLast("/json".count))
            return try await inspectDistribution(request, name: name)
        }
        if path.hasPrefix("/images/") { return try await imageRoute(request, tail: String(path.dropFirst(8))) }
        if parts.count == 2 && parts[0] == "volumes" {
            if request.method == "DELETE" && store.snapshot().enginePodVolumes[parts[1]] != nil {
                try store.checkComposeVolumeInstances(request, deleting: parts[1])
            }
            if let response = try await enginePodVolumeRoute(request, name: parts[1]) { return response }
            guard let volume = store.snapshot().volumes[parts[1]] else { throw missing("volume", parts[1]) }
            if request.method == "GET" {
                var result = volume
                if request.query["dockair-external-instance"] == ["1"] {
                    result["DockAirInstance"] = .string(try store.externalVolumeInstance(parts[1]))
                }
                return try Response(json: result)
            }
            if request.method == "DELETE" {
                try store.checkComposeVolumeInstances(request, deleting: parts[1])
                try store.removeVolume(parts[1])
                emitVolumeEvent("destroy", volume: volume)
                return Response()
            }
        }
        if parts.count == 2 && parts[0] == "networks" { return try await networkRoute(request, ref: parts[1]) }
        throw unsupported(request.method + " " + path)
    }

    func lookup(_ ref: String) async throws -> (ContainerRecord, JSON?) {
        var record = try await stockContainer(ref)
        while true {
            do { return (record, try await runtime.container(record.runtimeName)) } catch {
                guard runtimeError(error).status == 404 else { throw error }
                // A concurrent pre-start connect can retire the original while inspect is awaiting Apple.
                guard let current = store.snapshot().containers[record.id], current.runtimeName != record.runtimeName
                else { return (record, nil) }
                record = current
            }
        }
    }
    private func info() async throws -> Response {
        let snapshot = store.snapshot()
        let pods = try await podMembers()
        let count = snapshot.containers.count + pods.count
        let native = Dictionary(
            (try await runtime.containers()).map { ($0["id"].string, $0) }, uniquingKeysWith: { _, new in new })
        let running =
            snapshot.containers.values.filter {
                ["running", "restarting"].contains(dockerContainerState($0, native[$0.runtimeName]))
            }.count + pods.values.filter { ["running", "restarting"].contains($0.state) }.count
        let images = try imageIdentityGroups(await runtime.images())
        return try Response(json: [
            "ID": "dockair", "Name": "dockair", "ServerVersion": .string(dockerEngineVersion),
            "Containers": .integer(Int64(count)), "ContainersRunning": .integer(Int64(running)),
            "ContainersStopped": .integer(Int64(count - running)), "ContainersPaused": 0,
            "Images": .integer(Int64(images.count)),
            "Driver": "apple-container", "DockerRootDir": .string(store.directory), "LoggingDriver": "apple-container",
            // Buildx uses this exact API feature marker before it will send a multi-platform
            // --load. The actual native store and its Apple-managed snapshots are identified alongside it.
            "DriverStatus": [
                ["driver-type", "io.containerd.snapshotter.v1"],
                ["Image store", "Apple Container (DockAir Buildx adapter)"],
            ],
            "OperatingSystem": "DockAir on macOS", "OSType": "linux", "Architecture": "aarch64",
            "SystemTime": .string(Date().ISO8601Format(.init(includingFractionalSeconds: true))),
            "NCPU": .integer(Int64(ProcessInfo.processInfo.processorCount)),
            "MemTotal": .integer(Int64(ProcessInfo.processInfo.physicalMemory)),
            "Plugins": ["Volume": ["local"], "Network": ["bridge", "null"], "Log": ["apple-container"]],
            "Warnings": [
                "Docker API subset; see docs/COMPATIBILITY.md for Buildx and runtime limits."
            ],
        ])
    }
}

func checkRegistryAuth(_ request: Request) throws {
    let unsupportedAuth = unsupported("per-request registry authentication for classic builds; use docker buildx build")
    if try DockerRegistryCredentials.header(request) != nil {
        throw unsupportedAuth
    }
    if let header = request.headers["x-registry-config"], !header.isEmpty {
        guard case .object(let registries) = try DockerRegistryCredentials.decodeHeader(header) else {
            throw invalid("invalid registry configuration header")
        }
        for auth in registries.values where try DockerRegistryCredentials.parse(auth) != nil {
            throw unsupportedAuth
        }
    }
}
