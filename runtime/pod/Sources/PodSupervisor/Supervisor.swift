import Containerization
import Darwin
import Foundation

/// A tail of each stream remains available even after the member exits.
final class LogTail: Writer, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    private var dropped = 0
    private let capacity = 256 * 1024
    private let ordered: OrderedLog?
    private let stream: UInt8

    init(ordered: OrderedLog? = nil, stream: UInt8 = 1) {
        self.ordered = ordered
        self.stream = stream
    }

    func write(_ data: Data) throws {
        lock.withLock {
            ordered?.append(data, stream: stream)
            let overflow = max(0, bytes.count + data.count - capacity)
            dropped += overflow
            bytes.removeFirst(min(overflow, bytes.count))
            bytes.append(contentsOf: data.suffix(capacity))
        }
    }
    func close() throws {}
    var snapshot: (Data, Int) { lock.withLock { (bytes, dropped) } }
    var orderedSnapshot: (Data, Int)? { ordered?.snapshot }
}

struct MemberState: Codable, Sendable {
    var state: String
    var incarnation: String
    var runID: String?
    var startedAt: String?
    var exitCode: Int32?
    var lastExitCode: Int32?
    var error: String?
    var restartCount = 0
}

struct Request: Decodable, Sendable {
    let op: String
    let expectedIncarnation: String?
    let expectedRunID: String?
    let expectedOwnerIncarnation: String?
    let expectedFollowers: [String: String]?
    let incarnation: String?
    let replacement: Configuration.Member?
    let dockerLogs: Bool?
    let member: String?
    let command: [String]?
    let signal: String?
    let timeoutSeconds: Int64?
    let execID: String?
    let stdin: Bool?
    let tty: Bool?
    let workingDir: String?
    let user: String?
    let environment: [String]?
    let rows: UInt16?
    let cols: UInt16?
}

struct Reply: Encodable, Sendable {
    var ok = true
    var started: Bool?
    var error: String?
    var members: [String: MemberState]?
    var endpoints: [String: [ProjectEndpoint]]?
    var publishedPorts: [String: [Configuration.Port]]?
    var deferMemberStart: Bool?
    var supportsMemberSecurityOptions: Bool?
    var supportsHealthChecks: Bool?
    var replaceableFollowers: [String]?
    var enrollableOwners: [String]?
    var liveBindOwners: [String]?
    var supportsOwnerEnrollment: Bool?
    var replaceableOwners: [String]?
    var replaceableOwnerGroups: [String: [String]]?
    var staleFollowers: [String]?
    var addedOwners: [String]?
    var addedFollowers: [String]?
    var retainedIncarnations: [String]?
    var exitCode: Int32?
    var stdoutBase64: Data?
    var logJournalBase64: Data?
    var logDroppedBytes: Int?
    var stderrBase64: Data?
    var stdoutDroppedBytes: Int?
    var stderrDroppedBytes: Int?

    init() {}
    init(error: any Error) {
        self.ok = false
        self.error = String(describing: error)
    }
    init(output: LogTail, errors: LogTail, code: Int32? = nil) {
        self.exitCode = code
        let (stdout, stdoutDropped) = output.snapshot
        let (stderr, stderrDropped) = errors.snapshot
        stdoutBase64 = stdout
        stderrBase64 = stderr
        stdoutDroppedBytes = stdoutDropped
        stderrDroppedBytes = stderrDropped
        if code != nil && (stdoutDropped > 0 || stderrDropped > 0) {
            ok = false
            error = "exec output exceeded the capture limit"
        }
    }
}

actor Supervisor {
    var pods: [String: LinuxPod]
    var ownerVMs: [String: OwnerVM] = [:]
    var project: ProjectNetworks?
    var publishers: [String: [ProjectPortPublisher]] = [:]
    var publishedPorts: [String: [Configuration.Port]] = [:]
    var createdOwners: [String] = []
    // The explicit two-service provider replacement runs in a single VM.
    var pod: LinuxPod { pods[plan.id]! }
    let plan: Configuration
    let work: String
    let initialIncarnation: String
    var replacementDevices: [String: ReplacementDevices]
    var volumeNames: [String: String]
    // VZ holds each boot volume until that VM stops, including after the last
    // stopped follower using it has been removed from Docker's inventory.
    var attachedVolumes: [String: Set<String>] = [:]
    var members: [String: Configuration.Member]
    var physical: [String: String]
    var streams: [String: (LogTail, LogTail)]
    var states: [String: MemberState] = [:]
    var observers: [String: UUID] = [:]
    var retained: Set<String> = []
    var usedIncarnations: Set<String> = []
    let ownerTemplate: String?
    var addedOwners: Set<String> = []
    var retiredOwners: [String: String] = [:]
    var stagingOwners: [String: String] = [:]
    var ownerSwap: OwnerSwap?
    var lastOwnerFollowers: [String: [String: String]] = [:]
    var staleFollowers: Set<String> = []
    var followerStorage: [String: MemberStorageIdentity] = [:]
    var updatingOwnerDNS: Set<String> = []
    var addedFollowers: Set<String> = []
    var retiredFollowers: [String: String] = [:]
    var retirement: [String: FollowerRetirement] = [:]
    var slots: [String: Int] = [:]
    var pending: (op: String, name: String, expected: String, token: String, task: Task<Reply, Never>)?
    var lastCommitted: [String: (expected: String, token: String)] = [:]
    private var liveExecs: [String: (physical: String, process: LinuxProcess)] = [:]
    private var activeExecIDs: Set<String> = []
    private var healthExecMembers: [String: String] = [:]
    var executing: [String: Int] = [:]
    var stopping = false
    private var shutdown: Task<Void, Error>?
    var memberTransitions: [String: Task<Bool, Error>] = [:]
    var manualStops: Set<String> = []

    // The SDK uses the pod ID as a key for its own volume attachments.
    static func deviceID(_ base: String, podID: String) -> String { base == podID ? base + "-member" : base }

    static func newLogs() -> (LogTail, LogTail) {
        let log = OrderedLog()
        return (LogTail(ordered: log, stream: 1), LogTail(ordered: log, stream: 2))
    }

    init(plan: Configuration, work: String) throws {
        self.plan = plan
        self.work = work
        let token = String((work as NSString).lastPathComponent.dropFirst("da-pod-".count))
        try require(plan.liveReplacement != true || validIncarnation(token), "missing VM generation")
        self.initialIncarnation = token
        self.members = Dictionary(uniqueKeysWithValues: plan.members.map { ($0.name, $0) })
        self.physical = Dictionary(
            uniqueKeysWithValues: plan.members.enumerated().map { offset, member in
                (
                    member.name,
                    plan.liveReplacement != true
                        ? member.name : Self.deviceID("service-" + String(offset) + "-" + token, podID: plan.id)
                )
            })
        self.streams = Dictionary(uniqueKeysWithValues: plan.members.map { ($0.name, Self.newLogs()) })
        let disks = plan.members.flatMap(\.mounts).filter { $0.kind == .ext4 }
        let sources = try Dictionary(grouping: disks) { try canonical($0.source) }
        let names = Dictionary(uniqueKeysWithValues: sources.keys.sorted().enumerated().map { ($1, "volume-\($0)") })
        self.volumeNames = names
        let project = try plan.projectNetworks.map { try ProjectNetworks(plan: plan, names: $0) }
        self.project = project
        var pods: [String: LinuxPod] = [:]
        var devicesByOwner: [String: ReplacementDevices] = [:]
        for (index, owner) in plan.owners.enumerated() {
            let mounts = plan.members.filter { plan.owner(of: $0) == owner }.flatMap(\.mounts).filter {
                $0.kind == .ext4
            }
            attachedVolumes[owner] = Set(try mounts.map { try canonical($0.source) })
            let log = URL(fileURLWithPath: work).appendingPathComponent(
                index == 0 ? "kernel.log" : "kernel-\(index).log")
            if index > 0 {
                let fd = Darwin.open(log.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw posix("create private VM boot log") }
                Darwin.close(fd)
            }
            // A LinuxPod ID is also its volume mount registry key. Workload IDs
            // begin with an alphanumeric character, so this can never mask one.
            let vmID = project == nil ? plan.id : "_project-\(index)"
            let manages = plan.liveReplacement == true && (project == nil || plan.projectManagerRoots?[owner] != nil)
            let devices = manages ? ReplacementDevices(podID: vmID) : nil
            devicesByOwner[owner] = devices
            let (pod, vm) = try Self.makePod(
                id: vmID, plan: plan, initfs: plan.projectInitfs?[owner] ?? plan.initfs, mounts: mounts,
                volumeNames: names, devices: devices, interfaces: project?.interfaces[owner] ?? [], bootLog: log)
            pods[owner] = pod
            ownerVMs[owner] = vm
        }
        self.pods = pods
        self.replacementDevices = devicesByOwner
        // Keep an immutable copy of the trusted init image. Attached boot disks can
        // subsequently change, so new privileged service roots must be checked against this copy.
        if project != nil && plan.deferMemberStart == true && plan.replacementDir != nil {
            let template = work + "/owner-template.ext4"
            guard clonefile(plan.initfs, template, UInt32(CLONE_NOFOLLOW)) == 0 else {
                throw posix("clone owner init template")
            }
            ownerTemplate = template
        } else {
            ownerTemplate = nil
        }
    }

    static func makePod(
        id: String, plan: Configuration, initfs: String, mounts: [Configuration.Attachment],
        volumeNames: [String: String], devices: ReplacementDevices?, interfaces: [any Containerization.Interface],
        bootLog: URL
    ) throws -> (LinuxPod, OwnerVM) {
        let groupSources = try Dictionary(grouping: mounts) { try canonical($0.source) }
        let volumes = try groupSources.keys.sorted().map { path in
            guard let name = volumeNames[path] else { throw Failure("missing pod volume name") }
            return LinuxPod.PodVolume(
                name: name,
                source: .diskImage(
                    path: URL(fileURLWithPath: path),
                    readOnly: groupSources[path]!.allSatisfy(\.readOnly)), format: "ext4")
        }
        let manager = OwnerVM(
            VZVirtualMachineManager(
                kernel: Kernel(path: URL(fileURLWithPath: plan.kernel), platform: .linuxArm),
                initialFilesystem: .block(format: "ext4", source: initfs, destination: "/", options: ["ro"])))
        let pod = try LinuxPod(
            id, vmm: manager, vm: .init(cpus: plan.cpus, memoryInBytes: plan.memoryMiB * 1024 * 1024)
        ) {
            config in
            config.extensions = [DirectoryShareAccess()]
            if let devices { config.extensions.append(devices) }
            config.shareProcessNamespace = false
            config.interfaces = interfaces
            config.volumes = volumes
            config.bootLog = .file(path: bootLog, append: false)
        }
        return (pod, manager)
    }

    func register(_ member: Configuration.Member, id: String, logs: (LogTail, LogTail)) async throws {
        let pod = pods[plan.owner(of: member)]!
        let isolate = replacementDevices[plan.owner(of: member)] != nil
        let storage =
            ownerTemplate != nil && isolate && plan.owner(of: member) != member.name
            ? try MemberStorageIdentity(member) : nil
        let mounts: [Mount] = try member.mounts.map { attachment in
            let options = (attachment.readOnly ? ["ro"] : []) + (isolate ? ["nodev"] : [])
            let source = try canonical(attachment.source)
            switch attachment.kind {
            case .directory: return .share(source: source, destination: attachment.destination, options: options)
            case .ext4:
                guard let volume = volumeNames[source] else { throw Failure("unexpected pod volume") }
                return .sharedMount(name: volume, destination: attachment.destination, options: options)
            }
        }
        let cpus = plan.cpus
        let memory = plan.memoryMiB * 1024 * 1024
        let projectDNS = plan.projectNetworks != nil
        let engineManaged = plan.deferMemberStart == true
        let root = Mount.block(
            format: "ext4", source: member.rootfs, destination: "/", options: isolate ? ["nodev"] : [])
        try await pod.addContainer(id, rootfs: root) {
            config in
            config.cpus = cpus
            config.memoryInBytes = memory
            if isolate { ReplacementDevices.isolate(&config, id: id) }
            if member.initProcess == true { config.useInit = true }
            if member.sysPtrace == true {
                config.process.capabilities.bounding.append(.sysPtrace)
                config.process.capabilities.permitted.append(.sysPtrace)
                config.process.capabilities.effective.append(.sysPtrace)
            }
            if member.seccompUnconfined == true { config.seccompProfile = .unconfined }
            if projectDNS { config.dns = .init(nameservers: ["127.0.0.11"]) }
            // Docker supplies /etc/hosts even for images that omit it. LinuxPod
            // writes the file on this member's private root at boot or hotplug.
            if engineManaged { config.hosts = .default }
            config.mounts += mounts
            config.process.arguments = member.command
            config.process.environmentVariables = member.environment
            config.process.workingDirectory = member.workingDir
            config.process.user = .init(uid: member.uid, gid: member.gid, username: member.user ?? "")
            config.process.stdout = logs.0
            config.process.stderr = logs.1
        }
        followerStorage[id] = storage
    }

    func boot() async throws {
        do {
            for member in plan.members {
                try await register(member, id: physical[member.name]!, logs: streams[member.name]!)
            }
            for owner in plan.owners {
                try await bootOwner(
                    owner, workload: plan.members.filter { plan.owner(of: $0) == owner },
                    ids: physical, dnsRoot: plan.projectDNSRoots?[owner],
                    managerRoot: plan.projectManagerRoots?[owner] ?? plan.managerRoot)
                if project != nil { updatingOwnerDNS.insert(owner) }
            }
            for member in plan.members {
                states[member.name] = MemberState(state: "created", incarnation: initialIncarnation)
            }
            if plan.deferMemberStart != true {
                for member in plan.members { try startPublishers(for: member) }
                for member in plan.members {
                    try await pods[plan.owner(of: member)]!.startContainer(physical[member.name]!)
                    states[member.name]?.state = "running"
                    observe(member)
                }
            }
            try persistStatus()
        } catch {
            stopping = true
            do { try await stopVMs() } catch let cleanup {
                throw Failure("\(error); project cleanup: \(cleanup)")
            }
            throw error
        }
    }

    func bootOwner(
        _ owner: String, workload: [Configuration.Member], ids: [String: String], dnsRoot: String?, managerRoot: String?
    ) async throws {
        let pod = pods[owner]!
        let dnsID = "_project-dns"
        var dnsLog: LogTail?
        if let project {
            dnsLog = try await ProjectNetworkServices.registerDNS(
                pod: pod, id: dnsID, root: dnsRoot!,
                helperDirectory: plan.projectDNSDirectory!, records: project.records(for: owner),
                upstream: project.endpoints[owner]?.first?.gateway)
        }
        let devices = replacementDevices[owner]
        if devices != nil { try await registerManager(owner: owner, root: managerRoot) }
        try await pod.create()
        createdOwners.append(owner)
        if let devices {
            try await devices.preparePrivateShares()
            for member in workload {
                let id = ids[member.name]!
                try followerStorage[id]?.verify(member)
                try devices.rememberShares(of: id, member: member)
                try await devices.createDeviceDirectory(id)
            }
            try await pod.startContainer(managerID)
        }
        if let dnsLog { try await ProjectNetworkServices.startDNS(pod: pod, id: dnsID, log: dnsLog) }
    }

    func startPublishers(for member: Configuration.Member) throws {
        guard let project else { return }
        do {
            for port in member.ports ?? [] {
                guard let address = project.endpoints[plan.owner(of: member)]?.first?.address else {
                    throw Failure("port lacks an endpoint")
                }
                let listener = try ProjectPortPublisher.start(
                    hostIP: port.hostIP, hostPort: UInt16(port.published), guestIP: address,
                    guestPort: UInt16(port.target))
                publishers[member.name, default: []].append(listener)
                publishedPorts[member.name, default: []].append(
                    .init(
                        target: port.target, published: Int(listener.port), hostIP: port.hostIP, protocol: port.protocol
                    ))
            }
        } catch {
            stopPublishers(for: member.name)
            throw error
        }
    }

    func stopPublishers(for name: String) {
        for listener in publishers.removeValue(forKey: name) ?? [] { listener.stop() }
        publishedPorts.removeValue(forKey: name)
    }

    func stopOwnerVM(_ name: String) async throws {
        if createdOwners.contains(name) {
            guard let pod = pods[name], let vm = ownerVMs[name] else { throw Failure("missing owner VM") }
            do { try await pod.stop() } catch {
                // LinuxPod enters a terminal error phase on a failed stop. Confirm
                // shutdown against the actual VZ instance before releasing any disk.
                try await vm.ensureStopped()
            }
            createdOwners.removeAll { $0 == name }
        } else {
            // The SDK may have started VZ before LinuxPod.create() returned an error.
            try await ownerVMs[name]?.ensureStopped()
        }
    }

    private func stopVMs() async throws {
        for name in Array(publishers.keys) { stopPublishers(for: name) }
        var failures: [String] = []
        let order = Array(createdOwners.reversed()) + ownerVMs.keys.filter { !createdOwners.contains($0) }
        for owner in order {
            do { try await stopOwnerVM(owner) } catch { failures.append("\(owner): \(error)") }
        }
        try require(failures.isEmpty, "VM shutdown failed: " + failures.joined(separator: "; "))
        createdOwners.removeAll()
        try project?.release()
    }

    func observe(_ member: Configuration.Member, restartDelay: Duration = .milliseconds(100)) {
        let pod = pods[plan.owner(of: member)]!
        let name = member.name
        let id = physical[member.name]!
        let revision = UUID()
        observers[name] = revision
        states[name]?.runID = revision.uuidString
        states[name]?.startedAt = Date().ISO8601Format(.init(includingFractionalSeconds: true))
        Task {
            var delay = restartDelay
            while true {
                let started = ContinuousClock.now
                do {
                    let status = try await pod.waitContainer(id)
                    guard observers[name] == revision else { return }
                    states[member.name]?.state = "exited"
                    states[member.name]?.exitCode = status.exitCode
                    states[member.name]?.lastExitCode = status.exitCode
                    try? persistStatus()
                    guard !stopping, !manualStops.contains(name), member.restart == "unless-stopped" else {
                        if plan.deferMemberStart == true { stopPublishers(for: name) }
                        return
                    }
                    #if DOCKAIR_POD_RESTART_API
                        if ContinuousClock.now - started >= .seconds(10) { delay = .milliseconds(100) }
                        states[member.name]?.state = "restarting"
                        try await Task.sleep(for: delay)
                        guard !stopping, observers[name] == revision else { return }
                        if plan.deferMemberStart == true {
                            _ = try await changeMember(
                                name, action: .start, restarting: revision, nextDelay: min(delay * 2, .seconds(5)))
                            return
                        }
                        try await pod.prepareExitedContainerForRestart(id)
                        guard !stopping, observers[name] == revision else { return }
                        try await pod.startContainer(id)
                        guard observers[name] == revision else { return }
                        states[member.name]?.restartCount += 1
                        states[member.name]?.state = "running"
                        states[member.name]?.exitCode = nil
                        try? persistStatus()
                        delay = min(delay * 2, .seconds(5))
                    #else
                        return
                    #endif
                } catch {
                    if !stopping && observers[name] == revision {
                        if plan.deferMemberStart == true { stopPublishers(for: name) }
                        states[member.name]?.error = String(describing: error)
                        states[member.name]?.state = "error"
                        try? persistStatus()
                    }
                    return
                }
            }
        }
    }

    func stop() async throws {
        if let shutdown { return try await shutdown.value }
        stopping = true
        let task = Task {
            if let pending { _ = await pending.task.value }
            for transition in Array(memberTransitions.values) { _ = await transition.result }
            let added = addedFollowers.union(addedOwners)
            let order =
                addedFollowers.sorted() + addedOwners.sorted()
                + plan.members.reversed().map(\.name).filter { !added.contains($0) }
            for name in order where states[name]?.state == "running" {
                guard let member = members[name] else { continue }
                let signal = (try? Signal(member.stopSignal ?? "TERM")) ?? .term
                try? await pods[plan.owner(of: member)]!.killContainer(physical[member.name]!, signal: signal)
            }
            let deadline = ContinuousClock.now + .seconds(5)
            while states.values.contains(where: { $0.state == "running" }) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            try await stopVMs()
        }
        shutdown = task
        try await task.value
    }

    func streamExec(_ request: Request, handles: StreamHandles, control: Int32) async -> Reply {
        defer { handles.interrupt.finish() }
        do {
            guard let name = request.member, let id = request.execID, !id.isEmpty, id.utf8.count <= 100,
                id.utf8.allSatisfy({
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
                }),
                let command = request.command, commandIsValid(command)
            else { throw Failure("invalid pod exec request") }
            let target = try resolve(name, pin: request.expectedIncarnation)
            func checkRun() throws {
                try checkRunning(name, target: target)
                try require(
                    request.expectedRunID == nil
                        || (request.expectedRunID == states[name]?.runID && memberTransitions[name] == nil),
                    "member process run changed")
            }
            try checkRun()
            guard let member = members[name], let pod = pods[plan.owner(of: member)] else {
                throw Failure("unknown VM")
            }
            try require(activeExecIDs.insert(id).inserted, "duplicate active exec ID")
            if request.expectedRunID != nil { healthExecMembers[id] = name }
            executing[name, default: 0] += 1
            defer {
                activeExecIDs.remove(id)
                healthExecMembers.removeValue(forKey: id)
                liveExecs.removeValue(forKey: id)
                finishExec(name)
            }
            let process = try await pod.execInContainer(target, processID: "exec-" + id) { config in
                config.arguments = command
                config.terminal = request.tty ?? false
                config.stdin = request.stdin == true ? handles.input : nil
                config.stdout = handles.output
                config.stderr = config.terminal ? nil : handles.errors
                if let cwd = request.workingDir {
                    try require(cwd.hasPrefix("/") && !cwd.utf8.contains(0), "invalid exec workdir")
                    config.workingDirectory = cwd
                }
                if let user = request.user {
                    try require(!user.isEmpty && !user.utf8.contains(0), "invalid exec user")
                    config.user = .init(username: user)
                }
                for entry in request.environment ?? [] {
                    let key = entry.prefix { $0 != "=" }
                    try require(!key.isEmpty && !entry.utf8.contains(0), "invalid exec environment")
                    config.environmentVariables.removeAll { $0.prefix { $0 != "=" } == key }
                    if entry.contains("=") { config.environmentVariables.append(entry) }
                }
            }
            do {
                #if DOCKAIR_POD_RESTART_API
                    if request.tty == true, let cols = request.cols, let rows = request.rows, cols > 0, rows > 0 {
                        process.setStreamConsoleSize(width: cols, height: rows)
                    }
                #endif
                try checkRun()
                try await process.start()
                try checkRun()
                liveExecs[id] = (target, process)
                let watch = dup(control)
                guard watch >= 0 else { throw posix("watch exec client") }
                let disconnect = DispatchSource.makeReadSource(fileDescriptor: watch, queue: .global())
                disconnect.setCancelHandler { Darwin.close(watch) }
                disconnect.setEventHandler {
                    // The client only reads after sending its handles. EOF or
                    // unexpected data means this specific attachment is gone.
                    disconnect.cancel()
                    handles.interrupt.finish()
                    #if DOCKAIR_POD_RESTART_API
                        process.cancelStreamDrain()
                    #endif
                    Task { try? await process.kill(.kill) }
                }
                disconnect.activate()
                defer { disconnect.cancel() }
                if request.tty == true, let cols = request.cols, let rows = request.rows, cols > 0, rows > 0 {
                    try await process.resize(to: .init(width: cols, height: rows))
                }
                var started = Reply()
                started.started = true
                ControlSocket.send(started, control)
                #if DOCKAIR_POD_RESTART_API
                    let status = try await process.waitForStreamExit()
                #else
                    let status = try await process.wait()
                #endif
                handles.interrupt.finish()
                try await process.delete()
                try require(handles.output.delivered && handles.errors.delivered, "client closed an exec output stream")
                var reply = Reply()
                reply.exitCode = status.exitCode
                return reply
            } catch {
                handles.interrupt.finish()
                try? await process.kill(.kill)
                _ = try? await process.wait(timeoutInSeconds: 3)
                try? await process.delete()
                throw error
            }
        } catch { return Reply(error: error) }
    }

    func request(_ request: Request) async -> Reply {
        do {
            if request.op == "stop" {
                try await stop()
                return Reply()
            }
            if request.op == "status" { return status() }
            if request.op == "replace-owner" { return try await replaceOwner(request) }
            if ownerSwap != nil,
                ["replace", "replace-follower", "add-owner", "remove-owner", "add-follower", "remove-follower"]
                    .contains(request.op)
            {
                throw Failure("an owner replacement is in progress")
            }
            if request.op == "replace" || request.op == "replace-follower" { return try await replace(request) }
            if request.op == "add-owner" || request.op == "remove-owner" { return try await changeOwner(request) }
            if request.op == "add-follower" || request.op == "remove-follower" {
                return try await changeFollower(request)
            }
            guard let name = request.member, let (out, err) = streams[name] else { throw Failure("unknown member") }
            let target = try resolve(name, pin: request.expectedIncarnation)
            if request.op == "start-member" || request.op == "stop-member" {
                var reply = Reply()
                if request.op == "start-member" {
                    reply.started = try await changeMember(
                        name, action: .start, incarnation: request.expectedIncarnation)
                } else {
                    let timeout = request.timeoutSeconds ?? 10
                    try require((0...3600).contains(timeout), "stop timeout must be 0–3600 seconds")
                    let signal = try Signal(request.signal ?? members[name]?.stopSignal ?? "TERM")
                    _ = try await changeMember(
                        name, action: .stop(signal, timeout), incarnation: request.expectedIncarnation)
                }
                return reply
            }
            if request.op == "logs" {
                if request.dockerLogs == true, let (data, dropped) = out.orderedSnapshot {
                    var reply = Reply()
                    reply.logJournalBase64 = data
                    reply.logDroppedBytes = dropped
                    return reply
                }
                return Reply(output: out, errors: err)
            }
            try require(!stopping && states[name]?.state == "running", "member is not running")
            guard let member = members[name], let pod = pods[plan.owner(of: member)] else {
                throw Failure("unknown VM")
            }
            switch request.op {
            case "resize-exec":
                guard let id = request.execID, let active = liveExecs[id], active.physical == target,
                    let cols = request.cols, let rows = request.rows
                else { throw Failure("unknown exec or invalid size") }
                try await active.process.resize(to: .init(width: cols, height: rows))
                return Reply()
            case "signal":
                switch request.signal {
                case "TERM": try await pod.killContainer(target, signal: .term)
                case "KILL": try await pod.killContainer(target, signal: .kill)
                default: throw Failure("expected signal TERM or KILL")
                }
                return Reply()
            case "exec":
                guard let command = request.command, commandIsValid(command) else {
                    throw Failure("missing or invalid exec arguments")
                }
                let timeout = request.timeoutSeconds ?? 60
                try require(1...3600 ~= timeout, "exec timeout must be 1–3600 seconds")
                let stdout = LogTail()
                let stderr = LogTail()
                executing[name, default: 0] += 1
                defer { finishExec(name) }
                let process = try await pod.execInContainer(target, processID: "exec-" + UUID().uuidString) { config in
                    config.arguments = command
                    config.stdout = stdout
                    config.stderr = stderr
                }
                do {
                    try checkRunning(name, target: target)
                    try await process.start()
                    try checkRunning(name, target: target)
                    let status = try await process.wait(timeoutInSeconds: timeout)
                    try await process.delete()
                    return Reply(output: stdout, errors: stderr, code: status.exitCode)
                } catch {
                    try? await process.kill(.kill)
                    _ = try? await process.wait(timeoutInSeconds: 3)
                    try? await process.delete()
                    throw error
                }
            default: throw Failure("unknown operation")
            }
        } catch {
            return Reply(error: error)
        }
    }

    func drainHealthExecs(_ name: String) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while healthExecMembers.values.contains(name) {
            for id in healthExecMembers.filter({ $0.value == name }).keys {
                if let (_, process) = liveExecs[id] {
                    #if DOCKAIR_POD_RESTART_API
                        process.cancelStreamDrain()
                    #endif
                    try? await process.kill(.kill)
                }
            }
            try require(ContinuousClock.now < deadline, "health probe cleanup is still pending")
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func finishExec(_ name: String) {
        if executing[name] == 1 { executing.removeValue(forKey: name) } else { executing[name]? -= 1 }
    }
}
