import ContainerAPIClient
import ContainerImagesServiceClient
import ContainerPersistence
import ContainerResource
import ContainerXPC
import Containerization
import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import Foundation
import Logging
import SystemPackage

public protocol RuntimeProcess: Sendable {
    func wait() async throws -> Int32
    func kill() async throws
    func resize(height: UInt16, width: UInt16) async throws
}

extension RuntimeProcess {
    public func resize(height: UInt16, width: UInt16) async throws { throw unsupported("runtime terminal resizing") }
}

/// The Docker layer depends on this port; the production adapter uses Apple's XPC clients.
public protocol ContainerRuntime: Sendable {
    /// The VM size a container gets when its request sets no limit.
    var defaultVMSize: VMSize { get }
    func health() async throws -> JSON
    func containers() async throws -> [JSON]
    func container(_ name: String) async throws -> JSON
    func create(_ record: ContainerRecord, network: String) async throws
    /// Prepare a second, never-started native configuration. The caller publishes its
    /// native name only after success and owns recovery of either side of the transaction.
    func stageNetworkReplacement(from previous: ContainerRecord, to next: ContainerRecord, primary: String) async throws
    func start(_ name: String, stdin: FileHandle?) async throws -> any RuntimeProcess
    func start(_ name: String, stdin: FileHandle?, stdout: FileHandle?, stderr: FileHandle?) async throws
        -> any RuntimeProcess
    func reconnect(_ name: String) async throws -> any RuntimeProcess
    func stop(_ name: String, seconds: Int32, signal: String?) async throws
    func kill(_ name: String, signal: String) async throws
    func delete(_ name: String, force: Bool) async throws
    func logs(_ name: String) async throws -> FileHandle
    /// Notify `started` once execution begins, before forwarding output. Health
    /// checks start their command deadline at this notification. On cancellation,
    /// stop the exec and await its cleanup before returning.
    func execute(
        _ name: String, request: JSON, stdin: FileHandle?,
        started: @escaping @Sendable (any RuntimeProcess) async -> Void,
        output: @escaping @Sendable (UInt8, Data) async throws -> Void
    )
        async throws -> Int32
    func images() async throws -> [JSON]
    func imageReferenceNames() async throws -> Set<String>
    func image(_ reference: String) async throws -> JSON
    func pull(
        _ reference: String, platform: String,
        progress: @escaping @Sendable (ImagePullProgress) async -> Void) async throws
    /// Root identity returned by the pull itself, if the adapter can attest it.
    func pullWithIdentity(
        _ reference: String, platform: String,
        progress: @escaping @Sendable (ImagePullProgress) async -> Void
    ) async throws -> LoadedImage?
    /// The ext4 image holding a created container's root filesystem, read for volume copy-up.
    func rootFilesystem(_ record: ContainerRecord) async throws -> String?
    /// Runnable platforms (`os/arch[/variant]`) of a stored or remote image, without pulling layers.
    func imagePlatforms(_ reference: String) async throws -> [String]
    /// What Apple's own lookup finds for a name. It can differ from `image`; see `storedImage`.
    func imageFoundByApple(_ reference: String) async throws -> (reference: String, digest: String)
    func tag(_ reference: String, target: String) async throws
    /// Descriptor returned by the tag operation itself, never inferred from a subsequent lookup.
    func tagWithIdentity(_ reference: String, target: String) async throws -> String?
    func push(_ reference: String) async throws
    /// Returns the published platforms if the native store had a partial index.
    func push(_ reference: String, auth: BasicAuthentication) async throws -> [String]
    func push(_ reference: String, client: any ContentClient) async throws -> [String]
    func deleteImage(_ reference: String) async throws
    /// Apple's image store usage: all allocated content and snapshot bytes, and
    /// the bytes not referenced by the given exact store references.
    func imageDiskUsage(activeReferences: Set<String>) async throws -> (total: Int64, reclaimable: Int64)
    /// Allocated bytes of a container's native bundle (root disk and logs).
    func containerDiskUsage(_ name: String) async throws -> Int64
    /// Apple's fully qualified store key for a user-supplied image reference.
    func normalizeImageReference(_ reference: String) throws -> String
    /// Apple's per-sandbox statistics for a running container.
    func stats(_ name: String) async throws -> JSON
    /// Flatten a running or stopped container's root filesystem into a tar.
    func export(_ name: String, to archive: String) async throws
    /// Compare a consistent rootfs snapshot against the original native image descriptor.
    func containerChanges(_ record: ContainerRecord, excluding: [String], directory: String) async throws -> [JSON]
    /// Exact store references of the configured init and builder images.
    func infrastructureImages() async throws -> Set<String>
    /// Remove one exact native store reference without normalizing it.
    func untagImage(_ storeReference: String) async throws
    /// Delete content and snapshots no image references; returns freed bytes.
    func collectImageGarbage() async throws -> Int64
    /// Load a validated OCI-layout tar into the shared native image store.
    func loadImages(from archive: String) async throws -> [String]
    /// Image references and root descriptors returned by the import itself.
    func loadImageDescriptions(from archive: String) async throws -> [LoadedImage]
    /// Save an OCI-layout tar of exact native store references to `archive`.
    func saveImages(_ references: [String], to archive: String) async throws
    /// Read immutable OCI content for a build session's authorized descriptors.
    func imageBlobSize(_ digest: String) async throws -> Int64
    func imageBlob(_ digest: String, offset: Int64, length: Int) async throws -> Data
    func networks() async throws -> [JSON]
    func createNetwork(name: String, internalOnly: Bool, subnet: String, labels: [String: String]) async throws
    func deleteNetwork(_ name: String) async throws
    /// `false` while the resolver is not answering yet; throws when the host cannot send to it.
    func checkDNSResolver(_ address: String) async throws -> Bool
    /// Isolated filesystem access for a stopped owned container. Closing the
    /// session stops its helper; commit publishes a successful upload afterward.
    func stoppedArchive(_ record: ContainerRecord, directory: String, writable: Bool) async throws
        -> any RuntimeArchiveSession
}

public protocol RuntimeArchiveSession: Sendable {
    var containerName: String { get }
    var root: String { get }
    func close() async throws
    func commit() async throws
}

extension ContainerRuntime {
    public func imageReferenceNames() async throws -> Set<String> {
        Set(try await images().map(imageStoreReference))
    }
    public func loadImageDescriptions(from archive: String) async throws -> [LoadedImage] {
        try await loadImages(from: archive).map { LoadedImage(reference: $0, descriptor: nil) }
    }
    public func stageNetworkReplacement(from previous: ContainerRecord, to next: ContainerRecord, primary: String)
        async throws
    {
        throw unsupported("pre-start network changes in this runtime")
    }
    public func start(_ name: String, stdin: FileHandle?, stdout: FileHandle?, stderr: FileHandle?) async throws
        -> any RuntimeProcess
    {
        guard stdout == nil && stderr == nil else { throw unsupported("separate workload output in this runtime") }
        return try await start(name, stdin: stdin)
    }
    public func imageBlobSize(_ digest: String) async throws -> Int64 {
        throw unsupported("native image content in this runtime")
    }
    public func imageBlob(_ digest: String, offset: Int64, length: Int) async throws -> Data {
        throw unsupported("native image content in this runtime")
    }
    public func stoppedArchive(_ record: ContainerRecord, directory: String, writable: Bool) async throws
        -> any RuntimeArchiveSession
    {
        throw unsupported("stopped-container archive access in this runtime")
    }
    public func reconnect(_ name: String) async throws -> any RuntimeProcess {
        throw unsupported("runtime process reconnection")
    }
    public func normalizeImageReference(_ reference: String) throws -> String { reference }
    public func push(_ reference: String, auth: BasicAuthentication) async throws -> [String] {
        throw unsupported("request-scoped registry push in this runtime")
    }
    public func push(_ reference: String, client: any ContentClient) async throws -> [String] {
        throw unsupported("request-scoped registry client in this runtime")
    }
    public func imagePlatforms(_ reference: String) async throws -> [String] { [] }
    public func imageFoundByApple(_ reference: String) async throws -> (reference: String, digest: String) {
        (reference, try await image(reference)["configuration"]["descriptor"]["digest"].string)
    }
    public func rootFilesystem(_ record: ContainerRecord) async throws -> String? { nil }
    public func imageDiskUsage(activeReferences: Set<String>) async throws -> (total: Int64, reclaimable: Int64) {
        throw unsupported("image disk usage in this runtime")
    }
    public func containerDiskUsage(_ name: String) async throws -> Int64 {
        throw unsupported("container disk usage in this runtime")
    }
    public func stats(_ name: String) async throws -> JSON { throw unsupported("container statistics in this runtime") }
    public func export(_ name: String, to archive: String) async throws {
        throw unsupported("container export in this runtime")
    }
    public func containerChanges(_ record: ContainerRecord, excluding: [String], directory: String) async throws
        -> [JSON]
    {
        throw unsupported("filesystem diff in this runtime")
    }
    public func infrastructureImages() async throws -> Set<String> {
        throw unsupported("image pruning in this runtime")
    }
    public func untagImage(_ storeReference: String) async throws {
        throw unsupported("image pruning in this runtime")
    }
    public func collectImageGarbage() async throws -> Int64 {
        throw unsupported("image pruning in this runtime")
    }
    public func tagWithIdentity(_ reference: String, target: String) async throws -> String? {
        try await tag(reference, target: target)
        return nil  // Adapters without an atomic result must not guess the actor ID.
    }
    public func saveImages(_ references: [String], to archive: String) async throws {
        throw unsupported("image save in this runtime")
    }
    public func start(_ name: String) async throws -> any RuntimeProcess { try await start(name, stdin: nil) }
    public func pull(_ reference: String, platform: String) async throws {
        try await pull(reference, platform: platform, progress: { _ in })
    }
    public func pullWithIdentity(
        _ reference: String, platform: String, progress: @escaping @Sendable (ImagePullProgress) async -> Void
    ) async throws -> LoadedImage? {
        try await pull(reference, platform: platform, progress: progress)
        return nil
    }
}

public struct NativeRuntime: ContainerRuntime {
    // Each Apple 1.8 client holds one XPC connection. After service unregistration
    // it can become permanently invalid. Connect per call, never replay a mutation.
    var client: ContainerClient { ContainerClient() }
    var networkClient: NetworkClient { NetworkClient() }
    let config: ContainerSystemConfig
    private let appRoot: URL
    private let initImage: String?
    private let logger = Logger(label: "io.dockair.runtime")

    /// Wait only on the read-only startup handshake, never on a workload operation.
    static func startupHealth(
        waitForRuntime: Bool,
        ping: () async throws -> SystemHealth = { try await ClientHealthCheck.ping(timeout: .seconds(10)) },
        pause: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> SystemHealth {
        var delay = 1
        while true {
            try Task.checkCancellation()
            do {
                let health = try await ping()
                try Task.checkCancellation()
                return try checkedHealth(health)
            } catch let error as ContainerizationError where waitForRuntime && error.code == .interrupted {
                try Task.checkCancellation()
                if delay == 1 {
                    let message = "Waiting for Apple Container before listening. Check container system status.\n"
                    try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
                }
                try await pause(.seconds(delay))
                delay = min(delay * 2, 10)
            }
        }
    }

    private static func checkedHealth(_ health: SystemHealth) throws -> SystemHealth {
        guard compatibleRuntimeVersion(health.apiServerVersion) else {
            throw APIError(502, "DockAir requires Apple Container 1.8.x; found \(health.apiServerVersion)")
        }
        return health
    }

    public init(initImage: String? = nil, waitForRuntime: Bool = false) async throws {
        let selectedInit = initImage ?? ProcessInfo.processInfo.environment["DOCKAIR_INIT_IMAGE"]
        if let selectedInit, selectedInit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw invalid("DOCKAIR_INIT_IMAGE must name a guest init image")
        }
        let health = try await Self.startupHealth(waitForRuntime: waitForRuntime)
        self.appRoot = health.appRoot
        let loaded = try await ConfigurationLoader.load(configurationFiles: [
            ConfigurationLoader.configurationFile(in: FilePath(health.appRoot.path), of: .appRoot),
            ConfigurationLoader.configurationFile(in: FilePath(health.installRoot.path), of: .installRoot),
        ])
        // Normalize before making this the configured default: upstream skips
        // normalization for that default, including short local image names.
        self.initImage = try selectedInit.map { value in
            var reference = try Reference.parse(value)
            if reference.domain == nil {
                reference = try Reference.parse("\(loaded.registry.domain)/\(value)")
            }
            reference.normalize()
            return reference.description
        }
        // The 1.8.0 package compiles its pinned vminit and builder tags into these
        // defaults; keep replacing the unversioned tags an older build could load.
        let vminit = VminitConfig(
            image: self.initImage
                ?? (loaded.vminit.image == "vminit:latest" ? pinnedVminitImage : loaded.vminit.image))
        let build = BuildConfig(
            rosetta: loaded.build.rosetta, cpus: loaded.build.cpus, memory: loaded.build.memory,
            image: loaded.build.image.hasSuffix("/builder:0.0.0") ? pinnedBuilderImage : loaded.build.image)
        config = ContainerSystemConfig(
            build: build, container: loaded.container, dns: loaded.dns,
            kernel: loaded.kernel, machine: loaded.machine, network: loaded.network,
            registry: loaded.registry, vminit: vminit)
    }

    /// Apple's `Parser.resources` starts from the configured `[container]` defaults.
    public var defaultVMSize: VMSize {
        VMSize(
            memory: Int64(config.container.memory.measurement.converted(to: .mebibytes).value) << 20,
            cpus: Int64(config.container.cpus))
    }
    public func health() async throws -> JSON {
        let health = try await ClientHealthCheck.ping(timeout: .seconds(5))
        return try JSON.encode(Self.checkedHealth(health))
    }
    public func containers() async throws -> [JSON] {
        try await client.list().map { try JSON.encode(ManagedContainer($0)) }
    }
    public func container(_ name: String) async throws -> JSON {
        try JSON.encode(ManagedContainer(await client.get(id: name)))
    }

    public func create(_ record: ContainerRecord, network: String) async throws {
        try await create(record, network: network, archiveFilesystem: nil)
    }

    func create(_ record: ContainerRecord, network: String, archiveFilesystem: Filesystem?) async throws {
        let q = record.config
        let h = q["HostConfig"]
        let groupIDs = try supplementalGroupIDs(h)
        let explicitCommand =
            q["Entrypoint"] == .null
            ? nil
            : (q["Entrypoint"].strings == [""] ? [] : q["Entrypoint"].strings) + q["Cmd"].strings
        if let explicitCommand, explicitCommand.isEmpty { throw invalid("no command specified") }
        let process = Flags.Process(
            cwd: q["WorkingDir"].optionalString, env: [], envFile: [],
            gid: nil, interactive: q["OpenStdin"].bool, tty: q["Tty"].bool, uid: nil, ulimits: try nativeUlimits(h),
            user: q["User"].optionalString)
        let capabilities = nativeCapabilities(h)
        var management = Flags.Management(
            arch: linuxVMArch(record.platform).arch, capAdd: capabilities.add, capDrop: capabilities.drop,
            cidfile: "", detach: true,
            dns: Flags.DNS(
                domain: nil, nameservers: record.serviceDNSPath == nil ? h["Dns"].strings : [],
                options: record.serviceDNSPath == nil ? h["DnsOptions"].strings : [],
                searchDomains: record.serviceDNSPath == nil ? h["DnsSearch"].strings : []),
            dnsDisabled: record.serviceDNSPath != nil, entrypoint: explicitCommand?.first, initImage: initImage,
            kernel: nil, kernelArgs: [],
            labels: [],
            maskedPaths: [], mounts: [], name: record.runtimeName,
            networks: containerNetworkOrder(record, primary: network), os: "linux",
            platform: record.platform.isEmpty ? nil : record.platform,
            publishPorts: try record.hasOnlyInternalNetworks ? [] : publishedPorts(h),
            publishSockets: [], readOnly: h["ReadonlyRootfs"].bool, readonlyPaths: [], remove: false,
            rosetta: linuxVMArch(record.platform).rosetta,
            // The ad-hoc runtime and Apple's release-signed vmnet helper belong to different
            // signing domains. Keep networked workloads and bridge anchors on Apple's handler.
            runtime: network == "none" && ProcessInfo.processInfo.environment["DOCKAIR_BALLOON_RUNTIME"] == "1"
                ? "container-runtime-dockair" : nil,
            ssh: false,
            shmSize: h["ShmSize"].int > 0 ? String(h["ShmSize"].int) : nil,
            tmpFs: try tmpfsMounts(q),
            useInit: h["Init"].bool, virtualization: false,
            volumes: record.mounts.filter { $0.filesystem == nil }.map {
                "\($0.source):\($0.destination)" + ($0.rw ? "" : ":ro")
            }
                + (record.serviceDNSPath.map { ["\($0):/etc/resolv.conf:ro"] } ?? [])
                + (record.hostsPath.map { ["\($0):/etc/hosts:ro"] } ?? [])
        )
        // The full initializer did not assign useInit before 1.6.0; keep it explicit.
        management.useInit = h["Init"].bool
        let sized = record.requirementSize
        let resource = Flags.Resource(
            cpus: h["NanoCpus"].int > 0 ? h["NanoCpus"].int / 1_000_000_000 : sized?.cpus,
            memory: h["Memory"].int > 0 ? String(h["Memory"].int) : sized?.memory.map { String($0) })
        let selected = management
        // The server snapshots the image from the description resolved here,
        // so a retag in between must re-resolve both steps together.
        try await retryingImageReferenceRace {
            let (base, kernel, initImage) = try await Utility.containerConfigFromFlags(
                id: record.runtimeName, image: q["Image"].string,
                arguments: explicitCommand.map { Array($0.dropFirst()) } ?? q["Cmd"].strings,
                process: process, management: selected, resource: resource, registry: .init(scheme: "https"),
                imageFetch: .init(maxConcurrentDownloads: 3), containerSystemConfig: config, progressUpdate: { _ in },
                log: logger
            )
            // Apple's helper resolves the name itself. Retry a concurrent retag; never run another image.
            let selected = try await storedImage(q["Image"].string)
            if selected.digest != base.image.digest {
                throw ContainerizationError(
                    .invalidState,
                    message: "descriptor mismatch: Apple Container resolves \(selected.reference) to a different"
                        + " image, \(base.image.reference). Give the image a new name with docker tag and use that")
            }
            var native = base
            // Apple's flag parser merges image ENV and expands bare flags from the daemon's host.
            // Apply the Engine config after image resolution so a bare name removes that image default.
            let environment = mergedImageEnvironment(q["Env"].strings, image: base.initProcess.environment)
            native.initProcess.environment = processEnvironmentOverrides(environment, tty: q["Tty"].bool)
                .compactMap { key, value in value.map { key + "=" + $0 } }.sorted()
            native.initProcess.supplementalGroups.append(contentsOf: groupIDs)
            var ownershipBinds: [ResolvedMount] = []
            var selectedInitSnapshot: String?
            if let initImage, record.mounts.contains(where: { $0.type == "bind" && $0.filesystem == nil }) {
                let guest = try await storedImage(initImage)
                let guestConfig = try await guest.config(for: .current)
                selectedInitSnapshot = try await guest.getSnapshot(platform: .current).source
                if guestConfig.config?.labels?["io.dockair.guest.bind-ownership"] == "1" {
                    ownershipBinds = record.mounts
                }
            }
            native.mounts = try nativeShareMounts(native.mounts, ownershipBinds: ownershipBinds)
            native.labels = nativeLabels(record)
            (native.readonlyPaths, native.maskedPaths) = nativeProcPaths(h)
            let hostname = attachmentHostname(record)
            let endpoints = q["NetworkingConfig"]["EndpointsConfig"]
            for (index, attachment) in native.networks.enumerated() {
                let key = attachment.network == "default" ? "bridge" : attachment.network
                let mac = try endpointMAC(endpoints[key])
                guard (index == 0 && hostname != nil) || mac != nil else { continue }
                let options = attachment.options
                native.networks[index] = AttachmentConfiguration(
                    network: attachment.network,
                    options: AttachmentOptions(
                        hostname: index == 0 ? (hostname ?? options.hostname) : options.hostname,
                        macAddress: mac ?? options.macAddress, mtu: options.mtu, aliases: options.aliases))
            }
            // Apple copied the image's STOPSIGNAL; Docker's StopSignal overrides it, as in Moby's merge.
            if !q["StopSignal"].string.isEmpty { native.stopSignal = q["StopSignal"].string }
            for mount in record.mounts where mount.filesystem != nil {
                guard mount.filesystem == "ext4" else { throw unsupported("volume filesystem") }
                native.mounts.append(
                    .block(
                        format: "ext4", source: mount.source, destination: mount.destination,
                        options: mount.rw ? [] : ["ro"]))
            }
            if let archiveFilesystem { native.mounts.append(archiveFilesystem) }
            try Task.checkCancellation()
            try await client.create(
                configuration: native, options: .init(autoRemove: archiveFilesystem != nil), kernel: kernel,
                initImage: initImage)
            if let selectedInitSnapshot {
                // The service resolves the init tag again during create. Its prepared
                // snapshot must match the image that selected the bind-mount protocol.
                do {
                    let path = appRoot.appendingPathComponent("containers").appendingPathComponent(record.runtimeName)
                    let prepared = try ArchiveInitialBundle(path: path).configuration
                    guard prepared.containerConfiguration?.labels["io.dockair.id"] == record.id,
                        prepared.initialFilesystem.source == selectedInitSnapshot
                    else { throw conflict("the selected init image changed while preparing the container") }
                } catch {
                    let actual = try await client.get(id: record.runtimeName)
                    guard actual.configuration.labels["io.dockair.id"] == record.id, actual.status == .stopped,
                        actual.startedDate == nil
                    else { throw conflict("init image verification failed and the native container changed") }
                    try await client.delete(id: record.runtimeName, force: false)
                    throw error
                }
            }
        }
    }

    /// Preflight before taking a target snapshot, and again before helper creation. Upstream
    /// may still refetch the init image if another client removes it after this check.
    func verifyDiffHelperPrerequisites() async throws {
        let initReference = initImage ?? config.vminit.image
        do {
            _ = try await storedImage(initReference).getSnapshot(platform: .current)
        } catch let error as APIError where error.status == 404 {
            throw unsupported("filesystem diff without a cached guest init image and snapshot")
        } catch let error as ContainerizationError where error.isCode(.notFound) {
            throw unsupported("filesystem diff without a cached guest init image and snapshot")
        }
        _ = try await ClientKernel.getDefaultKernel(for: .current)
    }

    /// The helper image is descriptor-pinned, with no CLI pull fallback.
    func createDiffHelper(_ configuration: ContainerConfiguration) async throws {
        try await verifyDiffHelperPrerequisites()
        let kernel = try await ClientKernel.getDefaultKernel(for: .current)
        try await client.create(
            configuration: configuration, options: .init(autoRemove: true), kernel: kernel,
            initImage: initImage ?? config.vminit.image)
    }

    public func start(_ name: String, stdin: FileHandle?) async throws -> any RuntimeProcess {
        try await start(name, stdin: stdin, stdout: nil, stderr: nil)
    }
    public func start(_ name: String, stdin: FileHandle?, stdout: FileHandle?, stderr: FileHandle?) async throws
        -> any RuntimeProcess
    {
        let process = try await client.bootstrap(id: name, stdio: xpcTransferStdio([stdin, stdout, stderr]))
        let observed = NativeProcess(containerID: name, processID: process.id)
        try await observed.start()
        return observed
    }
    public func reconnect(_ name: String) async throws -> any RuntimeProcess {
        guard try await client.get(id: name).status == .running else {
            throw conflict("container is no longer running: \(name)")
        }
        return NativeProcess(containerID: name, processID: name)
    }
    public func stop(_ name: String, seconds: Int32, signal: String?) async throws {
        try await client.stop(id: name, opts: .init(timeoutInSeconds: seconds, signal: signal))
    }
    public func kill(_ name: String, signal: String) async throws { try await client.kill(id: name, signal: signal) }
    public func delete(_ name: String, force: Bool) async throws { try await client.delete(id: name, force: force) }
    public func logs(_ name: String) async throws -> FileHandle {
        try await Self.openLogs(name)
    }

    static func openLogs(_ name: String) async throws -> FileHandle {
        let handles = try await ContainerClient().logs(id: name)
        guard let stdio = handles.first else { throw APIError(502, "runtime returned no log file") }
        for handle in handles.dropFirst() { try? handle.close() }
        // Upstream returns non-owning wrappers. Adopt the descriptor so a failed
        // HTTP handshake also releases it before the stream closure can run.
        return FileHandle(fileDescriptor: stdio.fileDescriptor, closeOnDealloc: true)
    }

    public func execute(
        _ name: String, request: JSON, stdin: FileHandle?,
        started: @escaping @Sendable (any RuntimeProcess) async -> Void,
        output: @escaping @Sendable (UInt8, Data) async throws -> Void
    )
        async throws -> Int32
    {
        let snapshot = try await client.get(id: name)
        var env = snapshot.configuration.initProcess.environment
        for item in request["Env"].strings {
            let key = item.split(separator: "=", maxSplits: 1).first!
            env.removeAll { $0.hasPrefix(key + "=") }
            if item.contains("=") { env.append(item) }
        }
        let cmd = request["Cmd"].strings
        let configuration = ProcessConfiguration(
            executable: cmd[0], arguments: Array(cmd.dropFirst()), environment: env,
            workingDirectory: request["WorkingDir"].optionalString
                ?? snapshot.configuration.initProcess.workingDirectory,
            terminal: request["Tty"].bool,
            user: request["User"].optionalString.map { .raw(userString: $0) }
                ?? snapshot.configuration.initProcess.user,
            supplementalGroups: snapshot.configuration.initProcess.supplementalGroups
        )
        let stdout = Pipe()
        let stderr = Pipe()
        defer {
            try? stdout.fileHandleForReading.close()
            try? stderr.fileHandleForReading.close()
            try? stdout.fileHandleForWriting.close()
            try? stderr.fileHandleForWriting.close()
        }
        let process = try await client.createProcess(
            containerId: name, processId: newID(), configuration: configuration,
            stdio: xpcTransferStdio([
                stdin, stdout.fileHandleForWriting, request["Tty"].bool ? nil : stderr.fileHandleForWriting,
            ]))
        try stdout.fileHandleForWriting.close()
        try stderr.fileHandleForWriting.close()
        let observed = NativeProcess(containerID: name, processID: process.id)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await observed.start()
            await started(observed)
            if Task.isCancelled {
                try? await signalNativeProcess(container: name, process: process.id)
                throw CancellationError()
            }
            return try await withThrowingTaskGroup(of: Int32?.self) { group in
                group.addTask {
                    try await pump(stdout.fileHandleForReading) { data in
                        if request["AttachStdout"].bool { try await output(1, data) }
                    }
                    return nil
                }
                group.addTask {
                    try await pump(stderr.fileHandleForReading) { data in
                        if request["AttachStderr"].bool { try await output(2, data) }
                    }
                    return nil
                }
                group.addTask { try await observed.wait() }
                var code: Int32 = -1
                do { for try await result in group { if let result { code = result } } } catch {
                    try? await signalNativeProcess(container: name, process: process.id)
                    group.cancelAll()
                    throw error
                }
                return code
            }
        } onCancel: {
            Task { try? await signalNativeProcess(container: name, process: process.id) }
        }
    }

    public func imageReferenceNames() async throws -> Set<String> {
        Set(try await ClientImage.list().map(\.reference))
    }
    public func images() async throws -> [JSON] {
        var result: [JSON] = []
        for image in try await ClientImage.list() {
            var resource = try JSON.encode(await image.toImageResource(containerSystemConfig: config))
            // ImageResource.name is a display name with the default registry
            // stripped. BuildKit matches fully qualified source identifiers.
            resource["buildReference"] = .string(image.description.reference)
            result.append(resource)
        }
        return result
    }
    public func image(_ reference: String) async throws -> JSON {
        try await retryingImageReferenceRace { try await resolvedImage(reference) }
    }
    private func storedImage(_ reference: String) async throws -> ClientImage {
        try DockAirCore.storedImage(reference, in: await ClientImage.list(), config: config)
    }
    private func resolvedImage(_ reference: String) async throws -> JSON {
        let image = try await storedImage(reference)
        let resource = try await image.toImageResource(containerSystemConfig: config)
        var result = try JSON.encode(resource)
        var variants = result["variants"].array
        let contentStore = RemoteContentStoreClient()
        for (index, variant) in resource.variants.enumerated() {
            let manifest = try await image.manifest(for: variant.platform)
            guard let content = try await contentStore.get(digest: manifest.config.digest) else {
                throw APIError(502, "image configuration blob is missing")
            }
            // The upstream OCI type omits Docker extensions such as Healthcheck,
            // Shell and Volumes. Keep the original config for Docker translation.
            variants[index]["config"] = try content.decode() as JSON
            // History maps nonempty config entries to manifest-order layers.
            // Descriptor sizes are blob bytes, not unpacked filesystem usage.
            variants[index]["layers"] = try JSON.encode(manifest.layers)
        }
        result["variants"] = .array(variants)
        return result
    }
    public func pull(
        _ reference: String, platform: String,
        progress: @escaping @Sendable (ImagePullProgress) async -> Void
    ) async throws {
        _ = try await pullWithIdentity(reference, platform: platform, progress: progress)
    }
    public func pullWithIdentity(
        _ reference: String, platform: String,
        progress: @escaping @Sendable (ImagePullProgress) async -> Void
    ) async throws -> LoadedImage? {
        let config = config
        let imagePlatform = try imagePlatform(platform)
        let image = try await withPullProgress(reference, progress: progress) { update in
            try await ClientImage.pull(
                reference: reference, platform: imagePlatform, containerSystemConfig: config, progressUpdate: update)
        }
        return LoadedImage(reference: image.reference, descriptor: try JSON.encode(image.description.descriptor))
    }
    public func imagePlatforms(_ reference: String) async throws -> [String] {
        try await ClientImage.platforms(reference: reference, containerSystemConfig: config).map(\.description)
    }
    public func imageFoundByApple(_ reference: String) async throws -> (reference: String, digest: String) {
        let image = try await ClientImage.get(reference: reference, containerSystemConfig: config)
        return (image.reference, image.digest)
    }
    public func tag(_ reference: String, target: String) async throws {
        _ = try await tagWithIdentity(reference, target: target)
    }
    public func tagWithIdentity(_ reference: String, target: String) async throws -> String? {
        let image = try await storedImage(reference)
        let tagged = try await image.tag(new: ClientImage.normalizeReference(target, containerSystemConfig: config))
        return tagged.description.descriptor.digest
    }
    public func push(_ reference: String) async throws {
        let image = try await storedImage(reference)
        try await image.push(scheme: .https, containerSystemConfig: config, progressUpdate: nil)
    }
    public func push(_ reference: String, auth: BasicAuthentication) async throws -> [String] {
        let client = try RegistryClient(
            reference: reference, auth: auth,
            tlsConfiguration: TLSUtils.makeEnvironmentAwareTLSConfiguration())
        return try await push(reference, client: client)
    }
    public func push(_ reference: String, client: any ContentClient) async throws -> [String] {
        let image = try await storedImage(reference)
        let ref = try Reference.parse(reference)
        // Apple's push RPC reads Keychain. Use its OCI exporter on the same immutable native
        // blobs so a Docker request can supply its own credentials without exporting a tar.
        return try await pushRegistryImage(
            ref, root: image.description.descriptor, contentStore: RemoteContentStoreClient(), client: client)
    }
    public func deleteImage(_ reference: String) async throws {
        try await ClientImage.delete(
            reference: ClientImage.normalizeReference(reference, containerSystemConfig: config))
    }
    public func normalizeImageReference(_ reference: String) throws -> String {
        try ClientImage.normalizeReference(reference, containerSystemConfig: config)
    }
    public func imageDiskUsage(activeReferences: Set<String>) async throws -> (total: Int64, reclaimable: Int64) {
        let usage = try await ClientImage.calculateDiskUsage(activeReferences: activeReferences)
        return (Int64(clamping: usage.totalSize), Int64(clamping: usage.reclaimableSize))
    }
    public func containerDiskUsage(_ name: String) async throws -> Int64 {
        Int64(clamping: try await client.diskUsage(id: name))
    }
    public func stats(_ name: String) async throws -> JSON { try JSON.encode(await client.stats(id: name)) }
    public func export(_ name: String, to archive: String) async throws {
        try await client.export(id: name, archive: URL(fileURLWithPath: archive))
    }
    public func infrastructureImages() async throws -> Set<String> {
        var result: Set<String> = []
        for reference in [config.build.image, config.vminit.image] {
            result.insert(reference)
            if let normalized = try? ClientImage.normalizeReference(reference, containerSystemConfig: config) {
                result.insert(normalized)
            }
        }
        return result
    }
    public func untagImage(_ storeReference: String) async throws {
        // Store keys are already normalized; dangling keys may not parse.
        try await ClientImage.delete(reference: storeReference, garbageCollect: false)
    }
    public func collectImageGarbage() async throws -> Int64 {
        // Apple's store lock serializes this with pull/load ingestion commits.
        let (_, freed) = try await ClientImage.cleanUpOrphanedBlobs()
        return Int64(clamping: freed)
    }
    public func loadImages(from archive: String) async throws -> [String] {
        try await loadImageDescriptions(from: archive).map(\.reference)
    }
    public func loadImageDescriptions(from archive: String) async throws -> [LoadedImage] {
        try Task.checkCancellation()
        let result = try await ClientImage.load(from: archive, force: false)
        guard result.rejectedMembers.isEmpty else { throw invalid("native image loader rejected archive members") }
        return try result.images.map {
            LoadedImage(reference: $0.reference, descriptor: try JSON.encode($0.description.descriptor))
        }
    }
    public func saveImages(_ references: [String], to archive: String) async throws {
        try Task.checkCancellation()
        let images = try await ClientImage.list()
        let selected = try references.map {
            let image = try DockAirCore.storedImage($0, in: images, config: config)
            return (reference: image.reference, root: image.description.descriptor)
        }
        try await archiveStoredImages(selected, from: RemoteContentStoreClient(), to: archive)
    }
    public func imageBlobSize(_ digest: String) async throws -> Int64 {
        guard let content = try await RemoteContentStoreClient().get(digest: digest) else {
            throw missing("image blob", digest)
        }
        return Int64(try content.size())
    }
    public func imageBlob(_ digest: String, offset: Int64, length: Int) async throws -> Data {
        guard offset >= 0, (1...65536).contains(length) else { throw invalid("invalid image blob range") }
        guard let content = try await RemoteContentStoreClient().get(digest: digest),
            let data = try content.data(offset: UInt64(offset), length: length)
        else { throw missing("image blob", digest) }
        return data
    }
    public func networks() async throws -> [JSON] { try await networkClient.list().map { try JSON.encode($0) } }
    public func createNetwork(name: String, internalOnly: Bool, subnet: String, labels: [String: String]) async throws {
        let configuration = try NetworkConfiguration(
            name: name, mode: internalOnly ? .hostOnly : .nat,
            ipv4Subnet: subnet.isEmpty ? nil : CIDRv4(subnet),
            labels: ResourceLabels(labels), plugin: "container-network-vmnet")
        _ = try await networkClient.create(configuration: configuration)
    }
    public func deleteNetwork(_ name: String) async throws { try await networkClient.delete(id: name) }
}

struct NativeProcess: RuntimeProcess {
    let containerID: String
    let processID: String
    private let observation: NativeExitObservation

    init(containerID: String, processID: String) {
        self.containerID = containerID
        self.processID = processID
        observation = NativeExitObservation(containerID: containerID, processID: processID)
    }

    func start() async throws { try await observation.start(containerID: containerID, processID: processID) }
    func wait() async throws -> Int32 { try await observation.wait() }
    func kill() async throws { try await signalNativeProcess(container: containerID, process: processID) }
    func resize(height: UInt16, width: UInt16) async throws {
        let request = XPCMessage(route: .containerResize)
        request.set(key: .id, value: containerID)
        request.set(key: .processIdentifier, value: processID)
        request.set(key: .width, value: UInt64(width))
        request.set(key: .height, value: UInt64(height))
        try await XPCClient(service: "com.apple.container.apiserver").send(request)
    }
}

/// Apple Container's XPC serializer (1.3.1–1.8.0) consumes descriptors with POSIX close,
/// leaving FileHandle unaware. Transfer independent descriptors whose wrappers
/// do not close on deallocation; the original owners retain valid handles.
/// These copies must be passed directly to bootstrap/createProcess, which consume
/// all three validated stdio entries before their first XPC suspension.
func xpcTransferStdio(_ handles: [FileHandle?]) throws -> [FileHandle?] {
    precondition(handles.count == 3)
    var transferred: [FileHandle?] = []
    do {
        for handle in handles {
            guard let handle else {
                transferred.append(nil)
                continue
            }
            let descriptor = fcntl(handle.fileDescriptor, F_DUPFD_CLOEXEC, 0)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            transferred.append(FileHandle(fileDescriptor: descriptor, closeOnDealloc: false))
        }
        return transferred
    } catch {
        for handle in transferred { try? handle?.close() }
        throw error
    }
}

/// ContainersHarness expects a Linux signal name. Since 1.6.1, ClientProcess.kill
/// sends one too; this adapter signals processes DockAir holds only by ID.
func signalNativeProcess(container: String, process: String) async throws {
    let request = XPCMessage(route: .containerKill)
    request.set(key: .id, value: container)
    request.set(key: .processIdentifier, value: process)
    request.set(key: .signal, value: "KILL")
    try await XPCClient(service: "com.apple.container.apiserver").send(request)
}

/// Apple's image service compares a listed descriptor with its reference's
/// current one, so a concurrent pull or tag that moves the reference fails the
/// lookup with `descriptor mismatch`. Resolve again, as Docker resolves a tag
/// once per request. Apple raises it before writing a container bundle or
/// state, so callers have not created native resources yet.
func retryingImageReferenceRace<T>(attempts: Int = 8, _ operation: () async throws -> T) async throws -> T {
    var attempt = 1
    while true {
        do { return try await operation() } catch let error as ContainerizationError
            where attempt < attempts && error.isCode(.invalidState) && error.message.hasPrefix("descriptor mismatch")
        {
            try await Task.sleep(for: .milliseconds(50 * attempt))
            attempt += 1
        }
    }
}

/// Apple 1.8 rejects these limits while building a VM configuration. Check
/// them up front so creation fails before ports, volumes or DNS state exist.
func validateNativeResources(memory: Int64, nanoCPUs: Int64) throws {
    do {
        if memory > 0 { try ContainerConfiguration.Resources.validate(memoryInBytes: UInt64(memory)) }
        if nanoCPUs > 0 { try ContainerConfiguration.Resources.validate(cpus: nanoCPUs / 1_000_000_000) }
    } catch { throw runtimeError(error) }
}

/// Moby's privileged mode also drops the OCI read-only and masked paths (`oci.WithPrivileged`),
/// so the workload can write `/proc/sys`: Docker in Docker enables IP forwarding there. Nil
/// keeps Apple's default set, which leaves `/proc/sys` read-only even with every capability.
func nativeProcPaths(_ host: JSON) -> (readonly: [String]?, masked: [String]?) {
    host["Privileged"].bool ? ([], []) : (nil, nil)
}

/// Moby gives a privileged container every capability and ignores CapAdd and CapDrop
/// (`caps.TweakCapabilities`). Each container is its own VM, so the devices it sees are
/// the VM's, never the host's.
func nativeCapabilities(_ host: JSON) -> (add: [String], drop: [String]) {
    host["Privileged"].bool ? (["ALL"], []) : (host["CapAdd"].strings, host["CapDrop"].strings)
}

/// Docker labels, image labels merged in, plus DockAir's ownership label. They are set on the
/// configuration directly: Apple's flag parser splits `key=value` at most twice and drops an
/// empty value, so a value containing `=` would be refused (`invalid label format`).
func nativeLabels(_ record: ContainerRecord) -> [String: String] {
    var labels = record.config["Labels"].stringMap
    labels["io.dockair.id"] = record.id
    return labels
}
func nativePlatform(_ platform: String) throws -> Platform? {
    if platform.isEmpty { return nil }
    guard ["linux/arm64", "linux/amd64"].contains(platform) else { throw unsupported("platform \(platform)") }
    return Platform(arch: String(platform.split(separator: "/")[1]), os: "linux")
}
/// A platform to pull. A build can use an image that no container here could run, as a `COPY --from` source.
func imagePlatform(_ platform: String) throws -> Platform? {
    platform.isEmpty ? nil : try Platform(from: platform)
}
func linuxVMArch(_ platform: String) -> (arch: String, rosetta: Bool) {
    platform.hasSuffix("amd64") ? ("amd64", true) : ("arm64", false)
}
func compatibleRuntimeVersion(_ version: String) -> Bool {
    version.range(
        of: #"^(container-apiserver version )?1\.8\.[0-9]+( \(build: [^)]+\))?$"#, options: .regularExpression) != nil
}
/// The Apple Container 1.8.0 release defaults, matching the pinned packages.
let pinnedVminitImage = "ghcr.io/apple/containerization/vminit:0.60.1"
let pinnedBuilderImage = "ghcr.io/apple/container-builder-shim/builder:0.13.3"

extension JSON { var optionalString: String? { string.isEmpty ? nil : string } }

func runtimeError(_ error: any Error) -> APIError {
    if let error = error as? APIError { return error }
    if let error = error as? ContainerizationError {
        if error.isCode(.notFound) { return APIError(404, error.description) }
        if error.isCode(.invalidArgument) { return APIError(400, error.description) }
        if error.isCode(.exists) || error.isCode(.invalidState) { return APIError(409, error.description) }
        if error.isCode(.unsupported) { return APIError(501, error.description) }
        if let cause = error.cause {
            let underlying = runtimeError(cause)
            if underlying.status != 500 { return APIError(underlying.status, error.description) }
        }
    }
    return APIError(500, String(describing: error))
}

/// Reads the bytes available now, up to `count`, never on NIO or Swift's cooperative executor.
/// A pipe, socket or terminal waits on a Dispatch read source, so an idle stream holds no thread.
/// GCD runs at most 64 constrained workers per process: when each idle exec, attach, log or
/// process pump blocked one, 64 idle streams stalled every other read in the gateway.
/// Regular files never wait for data and are read directly; a read source never fires at their end.
func readChunk(_ handle: FileHandle, count: Int = 32768) async throws -> Data {
    let descriptor = handle.fileDescriptor
    var info = stat()
    let regularFile = fstat(descriptor, &info) != 0 || (info.st_mode & S_IFMT) == S_IFREG
    return try await withCheckedThrowingContinuation { continuation in
        let queue = DispatchQueue.global(qos: .utility)
        // Foundation's read(upToCount:) can wait to fill the buffer on a pipe.
        // A POSIX read returns available bytes so live logs and exec output flow immediately.
        // Returns false only when a nonblocking stream has nothing yet, to keep waiting.
        @Sendable func attempt() -> Bool {
            var buffer = Data(count: count)
            while true {
                let amount = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, count) }
                if amount >= 0 {
                    buffer.count = amount
                    continuation.resume(returning: buffer)
                    return true
                }
                switch errno {
                case EINTR: continue
                case EAGAIN where !regularFile: return false
                default:
                    continuation.resume(throwing: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
                    return true
                }
            }
        }
        guard !regularFile else {
            queue.async { _ = attempt() }
            return
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { if attempt() { source.cancel() } }
        source.resume()
    }
}
func pump(_ handle: FileHandle, output: @Sendable (Data) async throws -> Void) async throws {
    while true {
        try Task.checkCancellation()
        let data = try await readChunk(handle)
        if data.isEmpty { return }
        try await output(data)
    }
}
