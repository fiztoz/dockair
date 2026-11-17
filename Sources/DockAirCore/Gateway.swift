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
    var dnsRetryAfter: [String: Date] = [:]
    var dnsErrors: [String: String] = [:]
    let anchorDefaultNetwork: Bool
    var anchorRetryAfter: Date?
    var anchorError: String?
    var anchorRetired = false
    var subscribers: [String: AsyncStream<JSON>.Continuation] = [:]
    var eventHistory = EventHistory()
    var consoles: [String: ConsoleSession] = [:]
    var execTasks: [String: Task<Void, Never>] = [:]
    var shutdown: (@Sendable () async -> Void)?
    /// The socket this gateway serves, which containers reach for `/var/run/docker.sock`.
    var engineSocket: String?
    /// Container creates received, including those still waiting for the mutation gate.
    var pendingCreates = 0

    public init(
        store: Store, runtime: any ContainerRuntime, containerBinary: String = "container",
        anchorDefaultNetwork: Bool = false
    ) {
        self.store = store
        self.runtime = runtime
        self.buildRunner = ProcessRunner(binary: containerBinary)
        self.anchorDefaultNetwork = anchorDefaultNetwork
    }
    public func onShutdown(_ action: @escaping @Sendable () async -> Void) { shutdown = action }
    func serving(socket: String) { engineSocket = socket }
    func closeStreams() async {
        closing = true
        await mutations.acquire()
        reconciliationTask?.cancel()
        reconciliationTask = nil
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
        let mutation =
            request.method == "POST" || request.method == "DELETE" || request.method == "PUT" || guestRead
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
                        "Details": ["Runtime": "Apple Container Swift/XPC 1.7.1", "Language": "Swift"],
                    ],
                ],
                "ApiVersion": .string(dockerAPIVersion), "MinAPIVersion": "1.41", "Os": "linux", "Arch": "arm64",
                "Experimental": false,
            ])
        case "GET /info": return try await info()
        case "GET /dockair/status":
            do {
                let health = try await runtime.health()
                return try Response(json: [
                    "version": .string(dockAirVersion), "apiVersion": .string(dockerAPIVersion),
                    "language": "Swift", "integration": "XPC", "runtime": "ready", "health": health,
                    "dataDir": .string(store.directory),
                    "serviceDNSErrors": .strings(dnsErrors),
                    "defaultNetworkAnchor": .string(
                        anchorDefaultNetwork ? anchorError ?? "running" : "disabled"),
                ])
            } catch {
                return try Response(json: [
                    "version": .string(dockAirVersion), "runtime": "unavailable",
                    "detail": .string(String(describing: error)), "dataDir": .string(store.directory),
                ])
            }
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
        case "POST /volumes/prune": return try pruneVolumes(request, apiMinor: apiMinor)
        case "GET /networks": return try await listNetworks(request)
        case "POST /networks/create": return try await createNetwork(request)
        case "POST /networks/prune": return try await pruneNetworks(request)
        case "GET /events": return try events(request)
        case "GET /system/df": return try await systemDiskUsage(request, apiMinor: apiMinor)
        case "POST /build/prune": return try await pruneBuildCache(request)
        case "POST /auth":
            throw unsupported("Docker credential synchronization; authenticate with container registry login")
        default: break
        }
        let parts = path.split(separator: "/").map(String.init)
        if parts.count == 3, parts[0] == "networks", request.method == "POST",
            ["connect", "disconnect"].contains(parts[2])
        {
            throw unsupported(
                "network connect/disconnect in Apple Container 1.7.1; recreate the container with all required networks"
            )
        }
        if parts.count >= 2 && parts[0] == "containers" {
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
        if path.hasPrefix("/images/") { return try await imageRoute(request, tail: String(path.dropFirst(8))) }
        if parts.count == 2 && parts[0] == "volumes" {
            guard let volume = store.snapshot().volumes[parts[1]] else { throw missing("volume", parts[1]) }
            if request.method == "GET" { return try Response(json: volume) }
            if request.method == "DELETE" {
                try store.removeVolume(parts[1])
                emit("volume", "destroy", parts[1])
                return Response()
            }
        }
        if parts.count == 2 && parts[0] == "networks" { return try await networkRoute(request, ref: parts[1]) }
        throw unsupported(request.method + " " + path)
    }

    func lookup(_ ref: String) async throws -> (ContainerRecord, JSON?) {
        let record = try store.container(ref)
        do { return (record, try await runtime.container(record.runtimeName)) } catch {
            if runtimeError(error).status == 404 { return (record, nil) }
            throw error
        }
    }
    private func info() async throws -> Response {
        let snapshot = store.snapshot()
        let native = Dictionary(
            (try await runtime.containers()).map { ($0["id"].string, $0) }, uniquingKeysWith: { _, new in new })
        let running = snapshot.containers.values.filter {
            ["running", "restarting"].contains(dockerContainerState($0, native[$0.runtimeName]))
        }.count
        let images = try imageIdentityGroups(await runtime.images())
        return try Response(json: [
            "ID": "dockair", "Name": "dockair", "ServerVersion": .string(dockerEngineVersion),
            "Containers": .integer(Int64(snapshot.containers.count)), "ContainersRunning": .integer(Int64(running)),
            "ContainersStopped": .integer(Int64(snapshot.containers.count - running)), "ContainersPaused": 0,
            "Images": .integer(Int64(images.count)),
            "Driver": "apple-container", "DockerRootDir": .string(store.directory), "LoggingDriver": "apple-container",
            "OperatingSystem": "DockAir on macOS", "OSType": "linux", "Architecture": "aarch64",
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
    guard let header = request.headers["x-registry-auth"], !header.isEmpty else { return }
    var text = header.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    text += String(repeating: "=", count: (4 - text.count % 4) % 4)
    guard let data = Data(base64Encoded: text), let auth = try? JSON.decode(data), case .object = auth else {
        throw invalid("invalid registry authentication header")
    }
    for key in ["username", "password", "identitytoken", "registrytoken"] {
        if auth.object.contains(where: { $0.key.lowercased() == key && !$0.value.isEmpty }) {
            throw unsupported(
                "forwarding Docker registry credentials; use container registry login and an empty Docker auth configuration"
            )
        }
    }
}
