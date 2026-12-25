import Darwin
import Foundation
import Security
import Synchronization

/// The physical container to retire, before or after publishing a new native identity.
struct NetworkReplacementCleanup: Codable, Sendable, Equatable {
    let runtimeName: String
    let resolverNetworkID: String?
}

public struct ContainerRecord: Codable, Sendable {
    public var id: String
    public var name: String
    public var runtimeName: String
    var networkReplacementCleanup: NetworkReplacementCleanup? = nil
    /// Host-only endpoints at native creation. Older guests keep their original NIC order.
    var internalAttachments: [String]?
    public var created: String
    public var config: JSON
    public var platform: String
    var imageManifest: ContainerImageManifest?
    public var mounts: [ResolvedMount]
    public var exitCode: Int32?
    public var finishedAt: String?
    public var runID: String?
    public var observedStart: String?
    public var terminalID: String?
    /// Native start timestamp of the last DockAir run with a persistent two-stream journal.
    var streamLogStart: String?
    /// Internal runtime settings; never read from Docker request fields.
    public var serviceDNSPath: String?
    var serviceLinks: [ContainerServiceLink]?
    /// The `--add-host` file mounted at /etc/hosts; internal like `serviceDNSPath`.
    public var hostsPath: String?
    public var restartCount: Int = 0
    public var manuallyStopped: Bool = false
    public var restartPending: Bool = false
    /// The VM size DockAir chose from Dev Container `hostRequirements` when no limit was set.
    var requirementSize: RequirementSize?
    enum CodingKeys: String, CodingKey {
        case id = "ID"
        case name = "Name"
        case runtimeName = "RuntimeName"
        case networkReplacementCleanup = "NetworkReplacementCleanup"
        case internalAttachments = "InternalAttachments"
        case created = "Created"
        case config = "Config"
        case platform = "Platform"
        case imageManifest = "ImageManifest"
        case mounts = "Mounts"
        case exitCode = "ExitCode"
        case finishedAt = "FinishedAt"
        case runID = "RunID"
        case observedStart = "ObservedStart"
        case terminalID = "TerminalID"
        case streamLogStart = "StreamLogStart"
        case serviceDNSPath = "ServiceDNSPath"
        case serviceLinks = "ServiceLinks"
        case hostsPath = "HostsPath"
        case restartCount = "RestartCount"
        case manuallyStopped = "ManuallyStopped"
        case restartPending = "RestartPending"
        case requirementSize = "RequirementSize"
    }
}
public struct ResolvedMount: Codable, Sendable {
    var type: String, name: String, source: String, destination: String
    var rw: Bool, anonymous: Bool
    /// Nil for existing host shares; ext4 for a private Linux block filesystem.
    var filesystem: String? = nil
    /// Original -v mode when it specifies consistency. Other records report their resolved access.
    var bindMode: String? = nil
    enum CodingKeys: String, CodingKey {
        case type = "Type"
        case name = "Name"
        case source = "Source"
        case destination = "Destination"
        case rw = "RW"
        case anonymous = "Anonymous"
        case filesystem = "Filesystem"
        case bindMode = "BindMode"
    }
    var docker: JSON {
        // A database bind backed by ext4 still reports its host folder, as Docker would.
        let shown = type == "bind" && filesystem == "ext4" ? (source as NSString).deletingLastPathComponent : source
        var result: JSON = [
            "Type": .string(type), "Source": .string(shown), "Destination": .string(destination),
            "Mode": .string(bindMode ?? (rw ? "rw" : "ro")), "RW": .bool(rw), "Propagation": "rprivate",
        ]
        if type == "volume" {
            result["Name"] = .string(name)
            result["Driver"] = "local"
        }
        return result
    }
}
extension ContainerRecord {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        runtimeName = try c.decode(String.self, forKey: .runtimeName)
        networkReplacementCleanup = try c.decodeIfPresent(
            NetworkReplacementCleanup.self, forKey: .networkReplacementCleanup)
        internalAttachments = try c.decodeIfPresent([String].self, forKey: .internalAttachments)
        created = try c.decode(String.self, forKey: .created)
        config = try c.decode(JSON.self, forKey: .config)
        platform = try c.decodeIfPresent(String.self, forKey: .platform) ?? ""
        imageManifest = try c.decodeIfPresent(ContainerImageManifest.self, forKey: .imageManifest)
        mounts = try c.decodeIfPresent([ResolvedMount].self, forKey: .mounts) ?? []
        exitCode = try c.decodeIfPresent(Int32.self, forKey: .exitCode)
        finishedAt = try c.decodeIfPresent(String.self, forKey: .finishedAt)
        runID = try c.decodeIfPresent(String.self, forKey: .runID)
        observedStart = try c.decodeIfPresent(String.self, forKey: .observedStart)
        terminalID = try c.decodeIfPresent(String.self, forKey: .terminalID)
        streamLogStart = try c.decodeIfPresent(String.self, forKey: .streamLogStart)
        serviceDNSPath = try c.decodeIfPresent(String.self, forKey: .serviceDNSPath)
        hostsPath = try c.decodeIfPresent(String.self, forKey: .hostsPath)
        restartCount = try c.decodeIfPresent(Int.self, forKey: .restartCount) ?? 0
        manuallyStopped = try c.decodeIfPresent(Bool.self, forKey: .manuallyStopped) ?? false
        restartPending = try c.decodeIfPresent(Bool.self, forKey: .restartPending) ?? false
        requirementSize = try c.decodeIfPresent(RequirementSize.self, forKey: .requirementSize)
    }
}
public struct Snapshot: Codable, Sendable {
    public var schema = 1
    public var containers: [String: ContainerRecord] = [:]
    public var volumes: [String: JSON] = [:]
    public var networks: [String: JSON] = [:]
    /// Last locally observed update of each native image reference.
    var imageTagTimes: [String: ImageTagTime] = [:]
    /// Docker resources handled by the opt-in Compose LinuxPod backend.
    public var enginePodContainers: [String: JSON] = [:]
    public var enginePodNetworks: [String: JSON] = [:]
    public var enginePodVolumes: [String: JSON] = [:]
    public var enginePodImageTasks: [String: JSON] = [:]
    /// Named volumes created without options. Each becomes ext4 when first mounted
    /// at or under an image-declared `VOLUME`, and otherwise stays a host directory.
    public var undecidedVolumes: Set<String> = []
    /// Volumes no container has mounted yet, so known to be empty. The first container created
    /// with one copies the image's content at its destination into it, as Moby does.
    public var pristineVolumes: Set<String> = []
    enum CodingKeys: String, CodingKey {
        case schema = "Schema"
        case containers = "Containers"
        case volumes = "Volumes"
        case networks = "Networks"
        case imageTagTimes = "ImageTagTimes"
        case enginePodContainers = "EnginePodContainers"
        case enginePodNetworks = "EnginePodNetworks"
        case enginePodVolumes = "EnginePodVolumes"
        case enginePodImageTasks = "EnginePodImageTasks"
        case undecidedVolumes = "UndecidedVolumes"
        case pristineVolumes = "PristineVolumes"
    }
    public init() {}
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decode(Int.self, forKey: .schema)
        containers = try c.decode([String: ContainerRecord].self, forKey: .containers)
        volumes = try c.decode([String: JSON].self, forKey: .volumes)
        networks = try c.decode([String: JSON].self, forKey: .networks)
        imageTagTimes = try c.decodeIfPresent([String: ImageTagTime].self, forKey: .imageTagTimes) ?? [:]
        enginePodContainers = try c.decodeIfPresent([String: JSON].self, forKey: .enginePodContainers) ?? [:]
        enginePodNetworks = try c.decodeIfPresent([String: JSON].self, forKey: .enginePodNetworks) ?? [:]
        enginePodVolumes = try c.decodeIfPresent([String: JSON].self, forKey: .enginePodVolumes) ?? [:]
        enginePodImageTasks = try c.decodeIfPresent([String: JSON].self, forKey: .enginePodImageTasks) ?? [:]
        undecidedVolumes = try c.decodeIfPresent(Set<String>.self, forKey: .undecidedVolumes) ?? []
        pristineVolumes = try c.decodeIfPresent(Set<String>.self, forKey: .pristineVolumes) ?? []
    }

    /// Resolve against this immutable view so a list and its anchors share
    /// the same metadata, even if the live Store changes during native reads.
    func container(_ reference: String) throws -> ContainerRecord {
        let ref = reference.hasPrefix("/") ? String(reference.dropFirst()) : reference
        if let exact = containers[ref] { return exact }
        let names = containers.values.filter { $0.name.lowercased() == ref.lowercased() }
        if names.count == 1 { return names[0] }
        if names.count > 1 { throw conflict("ambiguous container name: \(ref)") }
        let matches = ref.count >= 4 ? containers.values.filter { $0.id.hasPrefix(ref) } : []
        if matches.count == 1 { return matches[0] }
        if matches.count > 1 { throw conflict("ambiguous container ID: \(ref)") }
        throw missing("container", ref)
    }
}

public func newID() -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess)
    return bytes.map { String(format: "%02x", $0) }.joined()
}

/// Verifies ownership before changing permissions; refuses a symlink at the leaf.
public func privateDirectory(_ path: String) throws {
    try FileManager.default.createDirectory(
        atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var info = stat()
    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
        throw invalid("private directory must be a real directory owned by the current user: \(path)")
    }
    guard chmod(path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

/// Transactions publish in memory only after a synced atomic replacement on disk.
public final class Store: Sendable {
    public let directory: String
    private let state: Mutex<Snapshot>
    private let lockFD: Int32

    public init(directory: String) throws {
        self.directory = URL(fileURLWithPath: directory).standardizedFileURL.path
        try privateDirectory(self.directory)
        let fd = open(self.directory + "/daemon.lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw conflict("another DockAir daemon owns \(directory)")
        }
        do {
            let path = self.directory + "/state.json"
            var snapshot = Snapshot()
            if FileManager.default.fileExists(atPath: path) {
                snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
                guard snapshot.schema == 1 else {
                    throw invalid("unsupported DockAir state schema; state file preserved")
                }
            }
            try privateDirectory(self.directory + "/volumes")
            try privateDirectory(self.directory + "/builds")
            self.state = Mutex(snapshot)
            self.lockFD = fd
        } catch {
            close(fd)
            throw error
        }
    }
    deinit {
        // A forked child can retain the open-file description until exec even
        // with CLOEXEC. Release our lock before closing our descriptor.
        flock(lockFD, LOCK_UN)
        close(lockFD)
    }
    /// Whether a gateway holds this directory. One that is stopping does until its last request has ended.
    public static func isHeld(_ directory: String) -> Bool {
        let fd = open(directory + "/daemon.lock", O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { unlockAndClose(fd) }
        return flock(fd, LOCK_EX | LOCK_NB) != 0
    }
    public func snapshot() -> Snapshot { state.withLock { $0 } }
    public func update(_ change: (inout Snapshot) throws -> Void) throws {
        try state.withLock { current in
            var next = current
            try change(&next)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(next)
            let temporary = directory + "/.state-" + newID()
            let fd = open(temporary, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer {
                close(fd)
                unlink(temporary)
            }
            try data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    offset += n
                }
            }
            guard fsync(fd) == 0, rename(temporary, directory + "/state.json") == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            current = next
        }
    }
    public func container(_ reference: String) throws -> ContainerRecord {
        try snapshot().container(reference)
    }
}

/// Unlike actor isolation alone, this gate serializes a transaction across awaits.
/// `release` is synchronous so `Gateway.handle` can use `defer`.
final class MutationGate: Sendable {
    private struct State {
        var held = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private let state = Mutex(State())

    func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let granted = state.withLock { current -> Bool in
                if current.held {
                    current.waiters.append(continuation)
                    return false
                }
                current.held = true
                return true
            }
            if granted { continuation.resume() }
        }
    }
    func release() {
        let next = state.withLock { current -> CheckedContinuation<Void, Never>? in
            if current.waiters.isEmpty {
                current.held = false
                return nil
            }
            return current.waiters.removeFirst()
        }
        next?.resume()
    }
}

/// In-memory start/exit observations so waiters do not spin if `state.json` cannot be written.
final class ExitObservations: Sendable {
    private struct Run {
        let container: String
        var code: Int32?
        var failure: String?
        var waiters = 0
    }
    private struct Registration {
        let container: String
        var runID: String?
        var removed = false
        var removalCode: Int32?
    }
    private struct State {
        var runByContainer: [String: String] = [:]
        var runs: [String: Run] = [:]
        var registrations: [UUID: Registration] = [:]
        var pendingRemovalCodes: [String: Int32] = [:]

        mutating func prune(_ runID: String) {
            guard let run = runs[runID], run.waiters == 0, runByContainer[run.container] != runID else { return }
            runs.removeValue(forKey: runID)
        }

        mutating func select(_ runID: String?, for id: UUID) {
            guard var registration = registrations[id], registration.runID != runID else { return }
            let previous = registration.runID
            registration.runID = runID
            registrations[id] = registration
            if let runID { runs[runID]?.waiters += 1 }
            if let previous {
                runs[previous]?.waiters -= 1
                prune(previous)
            }
        }
    }
    private let state = Mutex(State())

    /// A response owns its registration even before its stream starts. Releasing
    /// the response (including a failed handshake) releases any historical run.
    final class Waiter: Sendable {
        private let observations: ExitObservations
        private let id: UUID
        fileprivate init(observations: ExitObservations, id: UUID) {
            self.observations = observations
            self.id = id
        }
        var runID: String? { observations.state.withLock { $0.registrations[id]?.runID } }
        var removal: (finished: Bool, code: Int32?) {
            observations.state.withLock {
                ($0.registrations[id]?.removed ?? false, $0.registrations[id]?.removalCode)
            }
        }
        func followCurrent() {
            observations.state.withLock { state in
                guard let registration = state.registrations[id] else { return }
                state.select(state.runByContainer[registration.container], for: id)
            }
        }
        deinit {
            observations.state.withLock { state in
                state.select(nil, for: id)
                state.registrations.removeValue(forKey: id)
            }
        }
    }

    func wait(container: String, nextRun: Bool = false) -> Waiter {
        let id = UUID()
        state.withLock { state in
            state.registrations[id] = Registration(container: container)
            if !nextRun { state.select(state.runByContainer[container], for: id) }
        }
        return Waiter(observations: self, id: id)
    }

    func started(container: String, runID: String) {
        state.withLock { state in
            state.pendingRemovalCodes.removeValue(forKey: container)
            let previous = state.runByContainer.updateValue(runID, forKey: container)
            if state.runs[runID] == nil { state.runs[runID] = Run(container: container) }
            state.runs[runID]?.failure = nil
            for (id, registration) in state.registrations
            where registration.container == container && registration.runID == nil {
                state.select(runID, for: id)
            }
            if let previous { state.prune(previous) }
        }
    }
    func finish(_ runID: String, code: Int32) {
        state.withLock {
            $0.runs[runID]?.code = code
            $0.runs[runID]?.failure = nil
        }
    }
    func fail(_ runID: String, message: String) { state.withLock { $0.runs[runID]?.failure = message } }
    func failure(_ runID: String) -> String? { state.withLock { $0.runs[runID]?.failure } }
    func runID(container: String) -> String? { state.withLock { $0.runByContainer[container] } }
    func code(_ runID: String) -> Int32? { state.withLock { $0.runs[runID]?.code } }
    /// Preserve a positively known native-removal result across metadata-save
    /// failure in this gateway. This is not a removal notification or durable state.
    func setPendingRemovalCode(container: String, code: Int32?) {
        state.withLock { $0.pendingRemovalCodes[container] = code }
    }
    func pendingRemovalCode(container: String) -> Int32? {
        state.withLock { $0.pendingRemovalCodes[container] }
    }
    /// Removal retires the container while already registered wait
    /// responses retain their result. Their last release prunes the run.
    func retire(container: String, exitCode: Int32?) {
        state.withLock { state in
            state.pendingRemovalCodes.removeValue(forKey: container)
            for (id, registration) in state.registrations where registration.container == container {
                state.registrations[id]?.removed = true
                state.registrations[id]?.removalCode = exitCode
            }
            state.runByContainer.removeValue(forKey: container)
            for (runID, run) in state.runs where run.container == container { state.prune(runID) }
        }
    }

}
