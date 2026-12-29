import Darwin
import Foundation

@testable import DockAirCore

actor FixtureRuntime: ContainerRuntime {
    var createCount = 0
    var deleteAttempts: [String] = []
    var forcedDeletes: [String] = []
    var failingDeletes: Set<String> = []
    func failDelete(_ name: String) { failingDeletes.insert(name) }
    func allowDelete(_ name: String) { failingDeletes.remove(name) }
    private var failAfterNetworkStage = false
    func failNetworkStage() { failAfterNetworkStage = true }
    func stageNetworkReplacement(from previous: ContainerRecord, to next: ContainerRecord, primary: String) async throws
    {
        _ = try container(previous.runtimeName)
        try await create(next, network: primary)
        if failAfterNetworkStage { throw APIError(502, "fixture network replacement failure") }
    }
    private var heldDeletion: String?
    private var deletionContinuation: CheckedContinuation<Void, Never>?
    var deletionPending: Bool { deletionContinuation != nil }
    func pauseDeletion(_ name: String) { heldDeletion = name }
    func releaseDeletion() {
        heldDeletion = nil
        deletionContinuation?.resume()
        deletionContinuation = nil
    }
    var records: [String: JSON] = [:]
    var networkRecords: [String: JSON] = [:]
    var listedImages: [JSON] = [fixtureImage]
    var imagesCallCount = 0
    var pushed: [String] = []
    var lastRecord: ContainerRecord?
    struct StopCall: Equatable {
        let name: String
        let seconds: Int32
        let signal: String?
    }
    var stopCalls: [StopCall] = []
    var imageStopSignal: String?
    var logPath: String?
    var heldProcess: ControlledProcess?
    var reconnectCount = 0
    var startCount = 0
    var executionCount = 0
    var startedExecutions = 0
    var execProcess: (any RuntimeProcess)?
    func useExecProcess(_ process: any RuntimeProcess) { execProcess = process }
    var healthCode: Int32 = 0
    var healthOutput = Data()
    var healthErrorOutput = Data()
    var healthDelay: Duration = .zero
    var healthStartDelay: Duration = .zero
    var cancelledExecutions = 0
    var filesystemChanges: [JSON] = []
    var changeRequests: [(record: ContainerRecord, excluded: [String], directory: String)] = []
    private var holdChanges = false
    private var changesContinuation: CheckedContinuation<Void, Never>?
    var changesPending: Bool { changesContinuation != nil }
    func useContainerChanges(_ changes: [JSON]) { filesystemChanges = changes }
    func pauseContainerChanges() { holdChanges = true }
    func releaseContainerChanges() {
        holdChanges = false
        changesContinuation?.resume()
        changesContinuation = nil
    }
    func containerChanges(_ record: ContainerRecord, excluding: [String], directory: String) async throws -> [JSON] {
        changeRequests.append((record, excluding, directory))
        if holdChanges { await withCheckedContinuation { changesContinuation = $0 } }
        try Task.checkCancellation()
        return filesystemChanges
    }
    var stoppedArchiveSession: FixtureArchiveSession?
    var stoppedArchiveCount = 0
    func useStoppedArchive(_ session: FixtureArchiveSession) { stoppedArchiveSession = session }
    func stoppedArchive(_ record: ContainerRecord, directory: String, writable: Bool) async throws
        -> any RuntimeArchiveSession
    {
        guard let stoppedArchiveSession else { throw unsupported("fixture stopped archives") }
        stoppedArchiveCount += 1
        return stoppedArchiveSession
    }
    var archiveResults: [String: CommandResult] = [:]
    var archiveRequests: [JSON] = []
    var archiveUploads: [Data] = []
    var buildKitConnections = 0
    var buildKitFinished = 0
    var loadedImageArchives: [Data] = []
    var imageBlobs: [String: Data] = [:]
    var imageBlobReads = 0
    func useImageBlobs(_ blobs: [String: Data]) { imageBlobs = blobs }
    func imageBlobSize(_ digest: String) throws -> Int64 {
        guard let data = imageBlobs[digest] else { throw missing("image blob", digest) }
        return Int64(data.count)
    }
    func imageBlob(_ digest: String, offset: Int64, length: Int) throws -> Data {
        imageBlobReads += 1
        guard let data = imageBlobs[digest], offset >= 0, offset <= data.count else {
            throw missing("image blob", digest)
        }
        let start = Int(offset)
        return data.subdata(in: start..<min(start + length, data.count))
    }
    var imageLoadReferences = ["docker.io/library/loaded:latest"]
    var importDescriptor: JSON?
    func setImportDescriptor(_ value: JSON) { importDescriptor = value }
    func loadImageDescriptions(from archive: String) async throws -> [LoadedImage] {
        try await loadImages(from: archive).map { LoadedImage(reference: $0, descriptor: importDescriptor) }
    }
    var failImageLoad = false
    private var holdImageLoad = false
    private var imageLoadContinuation: CheckedContinuation<Void, Never>?
    var imageLoadPending: Bool { imageLoadContinuation != nil }
    func pauseImageLoad() { holdImageLoad = true }
    func releaseImageLoad() {
        holdImageLoad = false
        imageLoadContinuation?.resume()
        imageLoadContinuation = nil
    }
    func setImageLoadFailure() { failImageLoad = true }
    /// Each `loadImages` and `tag` call in order, for tests of multi-step loads.
    var imageCalls: [String] = []
    /// References returned by successive loads; once empty, `imageLoadReferences` answers.
    var imageLoadQueue: [[String]] = []
    /// The 1-based `loadImages` call that fails, as `setImageLoadFailure` fails every call.
    var failImageLoadNumber: Int?
    var failTagTargets: Set<String> = []
    var tagCalls: [(source: String, target: String)] = []
    func queueImageLoads(_ references: [[String]]) { imageLoadQueue = references }
    func failImageLoadCall(_ number: Int) { failImageLoadNumber = number }
    func failTags(_ targets: Set<String>) { failTagTargets = targets }
    func loadImages(from archive: String) async throws -> [String] {
        if holdImageLoad { await withCheckedContinuation { imageLoadContinuation = $0 } }
        loadedImageArchives.append(try Data(contentsOf: URL(fileURLWithPath: archive)))
        imageCalls.append("load")
        if failImageLoad || failImageLoadNumber == loadedImageArchives.count {
            throw APIError(502, "fixture image load failure")
        }
        return imageLoadQueue.isEmpty ? imageLoadReferences : imageLoadQueue.removeFirst()
    }
    var savedImageReferences: [[String]] = []
    var imageSaveArchive = Data("fixture-image-save".utf8)
    var failImageSave = false
    func setImageSaveArchive(_ data: Data) { imageSaveArchive = data }
    func setImageSaveFailure() { failImageSave = true }
    func saveImages(_ references: [String], to archive: String) async throws {
        savedImageReferences.append(references)
        try imageSaveArchive.write(to: URL(fileURLWithPath: archive))
        if failImageSave { throw APIError(502, "fixture image save failure") }
    }
    /// Mirrors ClientImage.normalizeReference for the default registry domain.
    nonisolated func normalizeImageReference(_ reference: String) throws -> String {
        try canonicalImageReference(reference)
    }
    /// Canned output for `buildctl --addr ADDRESS SUBCOMMAND ...` in the builder.
    func buildCtlResult(_ subcommand: String, data: Data = Data(), code: Int32 = 0) {
        archiveResults[subcommand] = CommandResult(code: code, stdout: data, stderr: Data())
    }
    func archiveResult(_ operation: String, data: Data = Data(), code: Int32 = 0) {
        archiveResults["dockair-archive-" + operation] = CommandResult(code: code, stdout: data, stderr: Data())
    }
    private var holdExecStartup = false
    private var execStartupContinuation: CheckedContinuation<Void, Never>?
    var execStartupPending: Bool { execStartupContinuation != nil }
    func pauseExecStartup() { holdExecStartup = true }
    func releaseExecStartup() {
        holdExecStartup = false
        execStartupContinuation?.resume()
        execStartupContinuation = nil
    }
    private var holdCreate = false
    private var failCreate = false
    private var createContinuation: CheckedContinuation<Void, Never>?
    var createPending: Bool { createContinuation != nil }
    func setCreateFailure(_ value: Bool) { failCreate = value }
    func pauseCreate(failing: Bool) {
        holdCreate = true
        failCreate = failing
    }
    func releaseCreate() {
        holdCreate = false
        createContinuation?.resume()
        createContinuation = nil
    }
    var failStarts = false
    var deleteRequiresStopped = false
    func requireStoppedForDeletion() { deleteRequiresStopped = true }
    func setStartFailure(_ value: Bool) { failStarts = value }
    func probe(
        code: Int32, output: Data = Data(), delay: Duration = .zero, startDelay: Duration = .zero,
        stderr: Data = Data()
    ) {
        healthCode = code
        healthOutput = output
        healthErrorOutput = stderr
        healthDelay = delay
        healthStartDelay = startDelay
    }
    func holdProcess(_ process: ControlledProcess) { heldProcess = process }
    func replaceSnapshot(_ name: String, with snapshot: JSON) { records[name] = snapshot }
    func replaceNetwork(_ name: String, with snapshot: JSON) { networkRecords[name] = snapshot }
    func useLog(_ path: String) { logPath = path }
    private var runtimeAvailable = true
    func setRuntimeAvailable(_ available: Bool) { runtimeAvailable = available }
    func health() throws -> JSON {
        guard runtimeAvailable else { throw APIError(503, "fixture runtime offline") }
        return ["apiServerVersion": "1.8.0"]
    }
    enum InventoryFailure { case networks, containers }
    private var inventoryFailure: InventoryFailure?
    func failInventory(_ failure: InventoryFailure?) { inventoryFailure = failure }
    var containerListingCalls = 0
    func containers() throws -> [JSON] {
        containerListingCalls += 1
        if inventoryFailure == .containers { throw APIError(503, "container inventory unavailable") }
        return Array(records.values)
    }
    func container(_ name: String) throws -> JSON {
        guard let value = records[name] else { throw missing("container", name) }
        return value
    }
    func create(_ record: ContainerRecord, network: String) async throws {
        createCount += 1
        lastRecord = record
        if holdCreate { await withCheckedContinuation { createContinuation = $0 } }
        if failCreate { throw APIError(502, "fixture create failure") }
        try await Task.sleep(for: .milliseconds(30))
        var labels = record.config["Labels"]
        labels["io.dockair.id"] = .string(record.id)
        records[record.runtimeName] = [
            "id": .string(record.runtimeName),
            "status": [
                "state": "stopped",
                "networks": .array(
                    network == "none"
                        ? []
                        : containerNetworkOrder(record, primary: network).enumerated().map {
                            [
                                "network": .string($0.element),
                                "ipv4Address": .string("10.0.\($0.offset).\(createCount + 1)/24"),
                                "ipv4Gateway": .string("10.0.\($0.offset).1"),
                                "hostname": .string(record.runtimeName),
                            ]
                        }),
            ],
            "configuration": [
                "labels": labels,
                "mounts": .array(
                    record.mounts.map { ["source": .string($0.source), "destination": .string($0.destination)] }),
                "initProcess": ["executable": "sleep", "arguments": ["300"], "environment": []],
                "image": ["descriptor": ["digest": "sha256:fixture"]],
            ],
        ]
        // Native creation resolves the image again, even if the gateway already inspected the tag.
        if let actual = imageLookupOverrides[record.config["Image"].string],
            validBuildKitDescriptor(actual["configuration"]["descriptor"]),
            let variant = imageVariant(actual, platform: record.platform)
        {
            records[record.runtimeName]?["configuration"]["image"]["descriptor"] = actual["configuration"]["descriptor"]
            records[record.runtimeName]?["configuration"]["platform"] = variant["platform"]
        }
        // Apple copies the image's STOPSIGNAL; Docker's StopSignal overrides it.
        let requested = record.config["StopSignal"].string
        let stopSignal = requested.isEmpty ? imageStopSignal : requested
        if let stopSignal { records[record.runtimeName]?["configuration"]["stopSignal"] = .string(stopSignal) }
    }
    func setImageStopSignal(_ signal: String?) { imageStopSignal = signal }
    func start(_ name: String, stdin: FileHandle? = nil) throws -> any RuntimeProcess {
        if failStarts { throw APIError(502, "fixture start failure") }
        startCount += 1
        if var record = records[name] {
            var status = record["status"]
            status["state"] = "running"
            status["startedDate"] = .string(Date().addingTimeInterval(Double(startCount)).ISO8601Format())
            record["status"] = status
            records[name] = record
        }
        return heldProcess ?? FixtureProcess() as any RuntimeProcess
    }
    func reconnect(_ name: String) throws -> any RuntimeProcess {
        guard records[name]?["status"]["state"].string == "running" else { throw conflict("not running") }
        reconnectCount += 1
        return heldProcess ?? FixtureProcess() as any RuntimeProcess
    }
    func stop(_ name: String, seconds: Int32, signal: String?) {
        stopCalls.append(StopCall(name: name, seconds: seconds, signal: signal))
        if var record = records[name] {
            var status = record["status"]
            status["state"] = "stopped"
            record["status"] = status
            records[name] = record
        }
    }
    func kill(_ name: String, signal: String) throws {
        guard records[name]?["status"]["state"].string == "running" else {
            throw conflict("container is not running")
        }
    }
    func delete(_ name: String, force: Bool) async throws {
        deleteAttempts.append(name)
        if force { forcedDeletes.append(name) }
        if heldDeletion == name { await withCheckedContinuation { deletionContinuation = $0 } }
        if failingDeletes.contains(name) { throw APIError(502, "fixture delete failure") }
        if deleteRequiresStopped, !force, records[name]?["status"]["state"].string == "running" {
            throw conflict("native VM is still running")
        }
        records.removeValue(forKey: name)
    }
    func logs(_ name: String) throws -> FileHandle {
        guard let logPath else { throw unsupported("fixture logs") }
        return try FileHandle(forReadingFrom: URL(fileURLWithPath: logPath))
    }
    func execute(
        _ name: String, request: JSON, stdin: FileHandle?,
        started: @escaping @Sendable (any RuntimeProcess) async -> Void,
        output: @escaping @Sendable (UInt8, Data) async throws -> Void
    )
        async throws -> Int32
    {
        let command = request["Cmd"].strings
        executedCommands.append(command)
        executedRequests.append(request)
        if command == ["fixture-start-failure"] { throw APIError(500, "fixture startup failed") }
        if command == ["fixture-no-start-notification"] { return 0 }
        if command == ["fixture-burst"] {
            await started(FixtureProcess())
            for _ in 0..<2048 { try await output(1, Data(repeating: 0xAB, count: 4096)) }
            return 0
        }
        if command.count > 3, let result = archiveResults[command[3]] {
            archiveRequests.append(request)
            if let stdin { archiveUploads.append(try await drainUpload(stdin)) }
            await started(FixtureProcess())
            try await output(1, result.stdout)
            return result.code
        }
        let buildKit = command.last == "dial-stdio"
        guard command == ["fixture-echo"] || buildKit, let stdin else {
            executionCount += 1
            let code = healthCode
            do {
                if holdExecStartup { await withCheckedContinuation { execStartupContinuation = $0 } }
                try await Task.sleep(for: healthStartDelay)
                // The callback can release the detached HTTP response before this actor resumes.
                startedExecutions += 1
                await started(execProcess ?? FixtureProcess())
                try await output(1, healthOutput)
                if !healthErrorOutput.isEmpty { try await output(2, healthErrorOutput) }
                try await Task.sleep(for: healthDelay)
            } catch {
                cancelledExecutions += 1
                throw error
            }
            return code
        }
        let reader = FileHandle(fileDescriptor: dup(stdin.fileDescriptor), closeOnDealloc: true)
        if buildKit { buildKitConnections += 1 }
        defer {
            try? reader.close()
            if buildKit { buildKitFinished += 1 }
        }
        if buildKit, holdExecStartup { await withCheckedContinuation { execStartupContinuation = $0 } }
        try Task.checkCancellation()
        await started(FixtureProcess())
        if buildKit { try await output(2, Data("diagnostic-must-not-enter-protocol".utf8)) }
        try await pump(reader) { try await output(1, $0) }
        return buildKit ? 0 : 7
    }
    /// Drains an archive stdin pipe without a synchronous `readToEnd()`: the
    /// producer that feeds this pipe runs on the cooperative executor, so a
    /// blocking read here would block every worker and never see the writer.
    private func drainUpload(_ stdin: FileHandle) async throws -> Data {
        var uploaded = Data()
        while true {
            let chunk = try await readChunk(stdin)
            if chunk.isEmpty { return uploaded }
            uploaded.append(chunk)
        }
    }
    private var holdImageListing = false
    private var imageListingContinuation: CheckedContinuation<Void, Never>?
    var imageListingPending: Bool { imageListingContinuation != nil }
    func pauseImageListing() { holdImageListing = true }
    func releaseImageListing() {
        holdImageListing = false
        imageListingContinuation?.resume()
        imageListingContinuation = nil
    }
    func images() async -> [JSON] {
        imagesCallCount += 1
        if holdImageListing { await withCheckedContinuation { imageListingContinuation = $0 } }
        return listedImages
    }
    func addImage(_ image: JSON) { listedImages.append(image) }
    var imageLookups: [String] = []
    var imageLookupOverrides: [String: JSON] = [:]
    func setImageLookupOverrides(_ overrides: [String: JSON]) { imageLookupOverrides = overrides }
    func image(_ reference: String) -> JSON {
        imageLookups.append(reference)
        if let override = imageLookupOverrides[reference] { return override }
        return listedImages.first { $0["configuration"]["name"].string == reference } ?? listedImages[0]
    }
    private var appleLookups: [String: (reference: String, digest: String)] = [:]
    func useAppleLookup(_ name: String, finds reference: String, digest: String) {
        appleLookups[name] = (reference, digest)
    }
    func imageFoundByApple(_ name: String) -> (reference: String, digest: String) {
        appleLookups[name] ?? (name, image(name)["configuration"]["descriptor"]["digest"].string)
    }
    var failingTransferReference: String?
    private var holdPull = false
    private var pullContinuation: CheckedContinuation<Void, Never>?
    func holdImagePull() { holdPull = true }
    func releaseImagePull() {
        holdPull = false
        pullContinuation?.resume()
        pullContinuation = nil
    }
    var remotePlatforms = ["linux/arm64"]
    var rootFilesystemPath: String?
    var executedCommands: [[String]] = []
    var executedRequests: [JSON] = []
    func setRootFilesystem(_ path: String?) { rootFilesystemPath = path }
    func rootFilesystem(_ record: ContainerRecord) -> String? { rootFilesystemPath }
    var pullPlatforms: [String] = []
    func setRemotePlatforms(_ platforms: [String]) { remotePlatforms = platforms }
    var registryIsSilent = false
    func silenceRegistry() { registryIsSilent = true }
    func imagePlatforms(_ reference: String) async throws -> [String] {
        if registryIsSilent { try await Task.sleep(for: .seconds(60)) }
        return remotePlatforms
    }
    func pull(
        _ reference: String, platform: String,
        progress: @escaping @Sendable (ImagePullProgress) async -> Void
    ) async throws {
        _ = try await pullWithIdentity(reference, platform: platform, progress: progress)
    }
    func pullWithIdentity(
        _ reference: String, platform: String,
        progress: @escaping @Sendable (ImagePullProgress) async -> Void
    ) async throws -> LoadedImage? {
        if let failingTransferReference,
            try normalizeImageReference(reference) == normalizeImageReference(failingTransferReference)
        {
            throw APIError(502, "fixture pull failure")
        }
        pullPlatforms.append(platform)
        await progress(.init(bytes: 250, totalBytes: 1000, blobs: 1, totalBlobs: 3))
        if holdPull { await withCheckedContinuation { pullContinuation = $0 } }
        await progress(.init(bytes: 1000, totalBytes: 1000, blobs: 3, totalBlobs: 3))
        if pullReplacesImage {
            var replaced = image(reference)
            replaced["configuration"]["descriptor"]["digest"] = .string("sha256:" + String(repeating: "e", count: 64))
            imageLookupOverrides[reference] = replaced
        }
        return LoadedImage(reference: reference, descriptor: image(reference)["configuration"]["descriptor"])
    }
    /// A pull that moves the reference to a new image, for Moby's "Downloaded newer image".
    var pullReplacesImage = false
    func setPullReplacesImage(_ value: Bool) { pullReplacesImage = value }
    func tag(_ reference: String, target: String) throws {
        tagCalls.append((reference, target))
        imageCalls.append("tag \(target)")
        if failTagTargets.contains(target) { throw APIError(502, "fixture image tag failure") }
    }
    func tagWithIdentity(_ reference: String, target: String) throws -> String? {
        try tag(reference, target: target)
        return image(reference)["configuration"]["descriptor"]["digest"].optionalString
    }
    func push(_ reference: String) throws {
        if reference == failingTransferReference { throw APIError(502, "fixture push failure") }
        pushed.append(reference)
    }
    var deletedImages: [String] = []
    func deleteImage(_ reference: String) { deletedImages.append(reference) }
    var statsSamples: [String: JSON] = [:]
    var statsCalls = 0
    func setStats(_ name: String, _ sample: JSON) { statsSamples[name] = sample }
    func stats(_ name: String) throws -> JSON {
        statsCalls += 1
        guard let sample = statsSamples[name] else { throw APIError(502, "fixture statistics failure") }
        return sample
    }
    var exportContent = Data("fixture-rootfs-tar".utf8)
    var exports: [String] = []
    /// Simulates a guest that exits while Apple still reports it running.
    var stopDuringExport: Set<String> = []
    func stopDuringNextExport(_ name: String) { stopDuringExport.insert(name) }
    func export(_ name: String, to archive: String) throws {
        if failingDeletes.contains(name) { throw APIError(502, "fixture export failure") }
        if stopDuringExport.remove(name) != nil {
            records[name]?["status"]["state"] = "stopped"
            throw APIError(500, "cannot snapshot disk: container is not running")
        }
        try exportContent.write(to: URL(fileURLWithPath: archive))
        exports.append(name)
    }
    /// Disk model for Apple's usage call: blobs (content or snapshots) per
    /// image digest, plus bytes no image references.
    var diskBlobs: [String: [String: Int64]] = [:]
    var orphanBytes: Int64 = 0
    var diskUsageCalls = 0
    var containerSizes: [String: Int64] = [:]
    func setDiskBlobs(_ digest: String, _ blobs: [String: Int64]) { diskBlobs[digest] = blobs }
    func setOrphanBytes(_ bytes: Int64) { orphanBytes = bytes }
    func setContainerSize(_ name: String, _ bytes: Int64) { containerSizes[name] = bytes }
    func imageDiskUsage(activeReferences: Set<String>) -> (total: Int64, reclaimable: Int64) {
        diskUsageCalls += 1
        var all: [String: Int64] = [:]
        for blobs in diskBlobs.values { all.merge(blobs) { $1 } }
        let total = all.values.reduce(0, +) + orphanBytes
        var active: [String: Int64] = [:]
        for image in listedImages where activeReferences.contains(imageStoreReference(image)) {
            active.merge(diskBlobs[image["configuration"]["descriptor"]["digest"].string] ?? [:]) { $1 }
        }
        return (total, total - active.values.reduce(0, +))
    }
    var containerSizeQueries: [String] = []
    private var holdContainerSize = false
    private var containerSizeContinuation: CheckedContinuation<Void, Never>?
    var containerSizePending: Bool { containerSizeContinuation != nil }
    func pauseContainerSize() { holdContainerSize = true }
    func releaseContainerSize() {
        holdContainerSize = false
        containerSizeContinuation?.resume()
        containerSizeContinuation = nil
    }
    func containerDiskUsage(_ name: String) async throws -> Int64 {
        containerSizeQueries.append(name)
        if holdContainerSize { await withCheckedContinuation { containerSizeContinuation = $0 } }
        guard let size = containerSizes[name] else { throw missing("container", name) }
        return size
    }
    var infrastructure: Set<String> = []
    var untagged: [String] = []
    var garbageCollections = 0
    private var garbageCollectionFails = false
    func failGarbageCollection() { garbageCollectionFails = true }
    var garbageBytes: Int64 = 0
    func setInfrastructure(_ references: Set<String>) { infrastructure = references }
    func setGarbageBytes(_ bytes: Int64) { garbageBytes = bytes }
    func infrastructureImages() -> Set<String> { infrastructure }
    func untagImage(_ storeReference: String) throws {
        if failingDeletes.contains(storeReference) { throw APIError(502, "fixture untag failure") }
        guard let index = listedImages.firstIndex(where: { imageStoreReference($0) == storeReference }) else {
            throw missing("image", storeReference)
        }
        listedImages.remove(at: index)
        untagged.append(storeReference)
    }
    func collectImageGarbage() throws -> Int64 {
        garbageCollections += 1
        if garbageCollectionFails { throw APIError(502, "image collection unavailable") }
        defer { garbageBytes = 0 }
        return garbageBytes
    }
    func networks() throws -> [JSON] {
        if inventoryFailure == .networks { throw APIError(503, "network inventory unavailable") }
        return Array(networkRecords.values)
    }
    func createNetwork(name: String, internalOnly: Bool, subnet: String, labels: [String: String]) throws {
        // Apple's `ResourceLabels` accepts only lowercase keys.
        if let key = labels.keys.first(where: { $0 != $0.lowercased() }) {
            throw APIError(500, "LabelError(code: invalid_label_key_content, key: \(key))")
        }
        networkRecords[name] = [
            "id": .string(name), "configuration": ["labels": .strings(labels)],
            "status": ["ipv4Subnet": "10.0.0.0/24", "ipv4Gateway": "10.0.0.1"],
        ]
    }
    func deleteNetwork(_ name: String) throws {
        if failingDeletes.contains(name) { throw APIError(502, "fixture network delete failure") }
        networkRecords.removeValue(forKey: name)
    }
    var dnsResolverFailure: POSIXError?
    func failDNSResolver(_ error: POSIXError) { dnsResolverFailure = error }
    func checkDNSResolver(_ address: String) throws -> Bool {
        if let dnsResolverFailure { throw dnsResolverFailure }
        return true
    }
}
struct FixtureProcess: RuntimeProcess {
    func wait() async throws -> Int32 { 0 }
    func kill() async throws {}
}
actor ControlledProcess: RuntimeProcess {
    private var code: Int32?
    private var failed = false
    var waitCount = 0
    var sizes: [[UInt16]] = []
    func finish(_ code: Int32) { self.code = code }
    func fail() { failed = true }
    func wait() async throws -> Int32 {
        waitCount += 1
        while code == nil {
            if failed { throw APIError(502, "fixture wait interrupted") }
            try await Task.sleep(for: .milliseconds(5))
        }
        return code!
    }
    func kill() { code = 137 }
    func resize(height: UInt16, width: UInt16) { sizes.append([height, width]) }
}
let fixtureImage: JSON = [
    "configuration": [
        "name": "docker.io/library/alpine:3.22", "creationDate": "2026-09-08T00:00:00Z",
        "descriptor": ["digest": "sha256:fixture"],
    ],
    "variants": [
        [
            "platform": ["os": "linux", "architecture": "arm64"], "size": 1024,
            "config": [
                "config": [
                    "Cmd": ["sh"], "Env": ["PATH=/bin:/usr/bin"], "ExposedPorts": ["80/tcp": [:]],
                    "WorkingDir": "/home",
                ], "rootfs": ["type": "layers", "diff_ids": []],
            ],
        ]
    ],
]
let danglingFixtureImage: JSON = [
    "configuration": [
        "name": "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd",
        "creationDate": "2026-09-08T00:00:00Z",
        "descriptor": ["digest": "sha256:danglingfixture"],
    ],
    "variants": [
        [
            "platform": ["os": "linux", "architecture": "arm64"], "size": 1,
            "config": ["config": [:], "rootfs": ["type": "layers", "diff_ids": []]],
        ]
    ],
]
