import ContainerResource
import Darwin
import Foundation
import Synchronization
import Testing

@testable import DockAirCore

private actor JobExec: IsolatedExecProcess {
    enum Mode { case normal, lostStart, block, replaceVM }
    let mode: Mode
    var starts = 0
    var kills = 0
    var waits = 0

    init(_ mode: Mode) { self.mode = mode }

    func start() throws {
        starts += 1
        if mode == .lostStart { throw APIError(502, "lost start reply") }
    }

    func wait() async throws -> Int32 {
        waits += 1
        if mode == .block { try await Task.sleep(for: .seconds(60)) }
        return 23
    }

    func kill() { kills += 1 }
}

private actor JobFixture: RuntimeProcess {
    enum Fault {
        case none, replacePod, changeImage, attached, wrongCommand, loseCreate, loseStart, block, failCleanup
        case failTerminalPatch, loseTerminalReply, wrongMount, loseDiskCreate, loseDiskDelete
        case injectRuntimeClass, replaceScheduler, dropSchedulingGates, replaceDuringPodCheck
    }
    let cluster = ClusterFixture()
    let uid = UUID().uuidString.lowercased()
    var pod = JSON.null
    var job: IsolatedPod?
    var creates = 0
    var starts = 0
    var podGets = 0
    var logOpens = 0
    var execCreates = 0
    var disks: [VolumeConfiguration] = []
    var diskDeletes = 0

    func createDisk(_ id: String, _ owner: String) throws -> VolumeConfiguration {
        let disk = VolumeConfiguration(
            name: id, source: "/test/runtime/volumes/\(id)/volume.img",
            labels: ["io.dockair.isolated-volume": owner], options: ["size": "1g"], sizeInBytes: 1 << 30)
        disks.append(disk)
        if fault == .loseDiskCreate { throw APIError(502, "lost create reply") }
        return disk
    }

    func setDisks(_ value: [VolumeConfiguration]) { disks = value }

    func deleteDisk(_ id: String) throws {
        diskDeletes += 1
        disks.removeAll { $0.name == id }
        if fault == .loseDiskDelete { throw APIError(502, "lost delete reply") }
    }
    var replaceOnOpen = false
    var removed = [String]()
    var phases = [String]()
    var reasons = [String]()
    var fault: Fault
    let exitCode: Int32
    init(_ fault: Fault, exitCode: Int32 = 17) {
        self.fault = fault
        self.exitCode = exitCode
    }

    nonisolated func client(_ path: String, exec: JobExec? = nil) -> Kubernetes {
        var adapter = cluster.client(path).runtime
        adapter.kubectl = { args, input, _, _ in try await self.kube(args, input) }
        adapter.volumeRuntime = IsolatedVolumeRuntime(
            create: { try await self.createDisk($0, $1) }, list: { await self.disks },
            delete: { try await self.deleteDisk($0) })
        adapter.podVM = PodVMRuntime(
            create: { job, _, command, _ in try await self.create(job, command) },
            start: { job in try await self.start(job.vm) }, remove: { id in try await self.remove(id) },
            logs: { id in try await self.openLogs(id, path) })
        if let exec {
            adapter.podVM?.prepareExec = { job, request in
                await self.prepareExec(job, request, exec)
                return exec
            }
        }
        return Kubernetes(directory: path, runtime: adapter)
    }

    func prepareExec(_ saved: IsolatedPod, _ request: IsolatedExecRequest, _ exec: JobExec) async {
        execCreates += 1
        #expect(saved.nonce == job?.nonce)
        #expect(request.command == ["/bin/echo", "a b", "--flag"])
        #expect(request.stdin == nil)
        if exec.mode == .replaceVM {
            var live = await cluster.live
            live.nodes[saved.vm]?.jobLabel = "foreign"
            await cluster.replace(live)
        }
    }

    func kube(_ args: [String], _ input: Data?) async throws -> Data {
        switch args.first {
        case "create":
            pod = try JSON.decode(#require(input))
            #expect(pod["spec"]["schedulingGates"] == [["name": "dockair.local/isolated"]])
            #expect(pod["spec"]["schedulerName"] == "dockair-isolated")
            #expect(pod["spec"]["automountServiceAccountToken"] == false)
            pod["metadata"]["uid"] = .string(uid)
            switch fault {
            case .injectRuntimeClass:
                pod["spec"]["runtimeClassName"] = "other"
            case .replaceScheduler:
                pod["spec"]["schedulerName"] = "default-scheduler"
            case .dropSchedulingGates:
                var spec = pod["spec"].object
                spec.removeValue(forKey: "schedulingGates")
                pod["spec"] = .object(spec)
            default:
                break
            }
        case "get":
            podGets += 1
            if fault == .replaceDuringPodCheck, let job {
                var live = await cluster.live
                live.nodes[job.vm]?.jobLabel = "foreign"
                await cluster.replace(live)
            }
            if fault == .replacePod { pod["metadata"]["uid"] = .string(UUID().uuidString.lowercased()) }
            if fault == .changeImage { pod["spec"]["containers"] = [["name": "job", "image": "other"]] }
        case "patch":
            #expect(args.contains("--subresource=status"))
            let argument = try #require(args.last)
            #expect(argument.contains("/metadata/uid"))
            #expect(argument.contains("/status/phase"))
            let patch = try JSON.decode(Data(argument.utf8)).array
            let test: JSON = ["op": "test", "path": "/metadata/uid", "value": .string(uid)]
            #expect(patch.first == test)
            #expect(pod["metadata"]["uid"].string == uid)
            let phase = patch[1]["value"].string
            if fault == .failTerminalPatch, ["Succeeded", "Failed"].contains(phase) {
                fault = .none
                throw APIError(502, "terminal status patch failed")
            }
            phases.append(phase)
            reasons.append(patch[2]["value"].string)
            pod["status"] = ["phase": .string(phase), "reason": patch[2]["value"]]
            if fault == .loseTerminalReply, phase != "Running" {
                fault = .none
                throw APIError(502, "lost terminal patch reply")
            }
        default: Issue.record("unexpected kubectl operation")
        }
        return try pod.data()
    }

    func create(_ job: IsolatedPod, _ command: [String]) async throws {
        creates += 1
        self.job = job
        #expect(job.uid.uuidString.lowercased() == uid)
        var live = await cluster.live
        live.nodes[job.vm] = .init(created: Date(), isCluster: false, status: .stopped, jobLabel: job.owner)
        if let volume = job.volume {
            live.nodes[job.vm]?.mounts = [
                .volume(
                    name: volume.id, format: "ext4", source: volume.source(live.root),
                    destination: fault == .wrongMount ? "/wrong" : "/data", options: [])
            ]
        }
        if fault != .attached { live.nodes[job.vm]?.offlineCommand = fault == .wrongCommand ? ["/bin/true"] : command }
        await cluster.replace(live)
        if fault == .loseCreate { throw APIError(502, "ambiguous create") }
    }

    func replaceDuringOpen() { replaceOnOpen = true }
    func setPod(_ value: JSON) { pod = value }

    func openLogs(_ id: String, _ path: String) async throws -> FileHandle {
        #expect(id == job?.vm)
        logOpens += 1
        if replaceOnOpen {
            var live = await cluster.live
            live.nodes[id]?.jobLabel = "foreign"
            await cluster.replace(live)
        }
        return try FileHandle(forReadingFrom: URL(fileURLWithPath: path + "/output"))
    }

    func start(_ id: String) async throws -> JobFixture {
        #expect(id == job?.vm)
        starts += 1
        if fault == .loseStart { throw APIError(502, "ambiguous start") }
        var live = await cluster.live
        live.nodes[id]?.status = .running
        await cluster.replace(live)
        return self
    }

    func wait() async throws -> Int32 {
        if fault == .block { try await Task.sleep(for: .seconds(60)) }
        return exitCode
    }
    func kill() async throws { Issue.record("unverified kill") }

    func remove(_ id: String) async throws {
        if fault == .failCleanup {
            fault = .none
            throw APIError(502, "interrupted cleanup")
        }
        #expect(id == job?.vm)
        removed.append(id)
        var live = await cluster.live
        live.nodes[id] = nil
        await cluster.replace(live)
    }
}

private func withJob(
    _ fault: JobFixture.Fault, exitCode: Int32 = 17,
    _ test: (JobFixture, Kubernetes, String) async throws -> Void
) async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fixture = JobFixture(fault, exitCode: exitCode)
    _ = try await fixture.cluster.client(root).run(createDev)
    try await test(fixture, fixture.client(root), root)
}

private func runJob(_ client: Kubernetes) async throws -> Int32 {
    try await client.isolatedRun("dev", pod: "sample", image: "alpine", command: ["/bin/false"])
}

private func volumeJob(_ client: Kubernetes, volume: String = "cache") async throws -> Int32 {
    try await client.isolatedRun("dev", pod: "sample", image: "alpine", command: ["/bin/false"], volume: volume)
}

@Test func kubernetesIsolatedVolumeOutlivesJob() async throws {
    try await withJob(.none) { fixture, client, path in
        for key in ["/tmp", "../test", "v:/data", "", "foo,bar"] {
            await #expect(throws: APIError.self) { try await client.isolatedVolume("dev", action: .create(key)) }
        }
        await #expect(throws: APIError.self) { try await volumeJob(client) }
        #expect(await fixture.pod == .null)
        #expect(await fixture.disks.isEmpty)
        _ = try await client.isolatedVolume("dev", action: .create("cache"))
        let other = fixture.client(path)
        #expect(try await other.isolatedVolume("dev", action: .list).contains("cache"))
        await #expect(throws: APIError.self) { try await other.isolatedVolume("dev", action: .create("cache")) }
        let original = await fixture.disks
        #expect(try await volumeJob(other) == 17)
        try await other.cleanIsolated("dev")
        #expect(await fixture.disks == original)
        await #expect(throws: APIError.self) { try await client.run(.delete("dev")) }
        _ = try await other.isolatedVolume("dev", action: .delete("cache"))
        #expect(await fixture.diskDeletes == 1)
        #expect(await fixture.disks.isEmpty)
        _ = try await client.run(.delete("dev"))
    }
}

@Test func kubernetesIsolatedVolumeRejectsUnexpectedMountAndActiveDelete() async throws {
    try await withJob(.wrongMount) { fixture, client, _ in
        _ = try await client.isolatedVolume("dev", action: .create("cache"))
        await #expect(throws: APIError.self) { try await volumeJob(client) }
        #expect(await fixture.starts == 0)
        #expect(await fixture.removed.count == 1)
        #expect(await fixture.diskDeletes == 0)
    }
    try await withJob(.block) { fixture, client, path in
        _ = try await client.isolatedVolume("dev", action: .create("cache"))
        let task = Task { try await volumeJob(client) }
        defer { task.cancel() }
        try await eventually { await fixture.phases == ["Running"] }
        let other = fixture.client(path)
        await #expect(throws: APIError.self) { try await other.isolatedVolume("dev", action: .delete("cache")) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await fixture.diskDeletes == 0)
        #expect(await fixture.disks.count == 1)
    }
}

@Test func kubernetesIsolatedVolumeLostRepliesNeverReplay() async throws {
    try await withJob(.loseDiskCreate) { fixture, client, path in
        await #expect(throws: APIError.self) { try await client.isolatedVolume("dev", action: .create("cache")) }
        let other = fixture.client(path)
        let listing = try await other.isolatedVolume("dev", action: .list)
        #expect(listing.contains("unverified"))
        await #expect(throws: APIError.self) { try await other.isolatedVolume("dev", action: .create("cache")) }
        await #expect(throws: APIError.self) { try await other.isolatedVolume("dev", action: .delete("cache")) }
        await #expect(throws: APIError.self) { try await volumeJob(other) }
        #expect(await fixture.disks.count == 1)
        #expect(await fixture.diskDeletes == 0)
    }
    try await withJob(.loseDiskDelete) { fixture, client, path in
        _ = try await client.isolatedVolume("dev", action: .create("cache"))
        await #expect(throws: APIError.self) { try await client.isolatedVolume("dev", action: .delete("cache")) }
        let other = fixture.client(path)
        let listing = try await other.isolatedVolume("dev", action: .list)
        #expect(listing.contains("missing"))
        _ = try await other.isolatedVolume("dev", action: .delete("cache"))
        #expect(await fixture.diskDeletes == 1)
    }
}

@Test func kubernetesIsolatedVolumeRefusesAnotherAttachment() async throws {
    try await withJob(.none) { fixture, client, _ in
        _ = try await client.isolatedVolume("dev", action: .create("cache"))
        let disk = try #require(await fixture.disks.first)
        var live = await fixture.cluster.live
        let mount = Filesystem.volume(
            name: disk.name, format: disk.format, source: disk.source, destination: "/other", options: [])
        live.nodes["other"] = .init(created: Date(), isCluster: false, mounts: [mount])
        await fixture.cluster.replace(live)
        await #expect(throws: APIError.self) { try await volumeJob(client) }
        await #expect(throws: APIError.self) { try await client.isolatedVolume("dev", action: .delete("cache")) }
        #expect(await fixture.pod == .null)
        #expect(await fixture.diskDeletes == 0)
    }
}

@Test func kubernetesIsolatedVolumeRejectsReplacement() async throws {
    try await withJob(.none) { fixture, client, _ in
        _ = try await client.isolatedVolume("dev", action: .create("cache"))
        let disk = try #require(await fixture.disks.first)
        for change in 0..<3 {
            var other = disk
            if change == 0 { other.creationDate.addTimeInterval(1) }
            if change == 1 { other.labels = [:] }
            if change == 2 { other.source = "/other/volume.img" }
            await fixture.setDisks([other])
            await #expect(throws: APIError.self) { try await volumeJob(client) }
            await #expect(throws: APIError.self) { try await client.isolatedVolume("dev", action: .delete("cache")) }
        }
        #expect(await fixture.diskDeletes == 0)
        #expect(await fixture.pod == .null)
    }
}

@Test func kubernetesIsolatedExitAndIdempotentCleanup() async throws {
    try await withJob(.none) { fixture, client, path in
        #expect(try await runJob(client) == 17)
        #expect(await fixture.phases == ["Running", "Failed"])
        try await fixture.client(path).cleanIsolated("dev")
        #expect(await fixture.removed.count == 1)
        #expect(try client.record("dev").isolated == nil)
    }
}

@Test func kubernetesIsolatedLostTerminalReplyDoesNotPatchTwice() async throws {
    try await withJob(.loseTerminalReply, exitCode: 0) { fixture, client, path in
        await #expect(throws: APIError.self) { try await runJob(client) }
        let reopened = fixture.client(path)
        try await reopened.cleanIsolated("dev")
        #expect(try reopened.record("dev").isolated == nil)
        #expect(await fixture.phases == ["Running", "Succeeded"])
        #expect(await fixture.reasons == ["IsolatedVM", "ExitCode0"])
        #expect(await fixture.removed.count == 1)
        #expect(await fixture.starts == 1)
    }
}

@Test func kubernetesIsolatedFailedTerminalPatchPreservesExitOnCleanup() async throws {
    for (code, phase) in [(Int32(17), "Failed"), (Int32(0), "Succeeded")] {
        try await withJob(.failTerminalPatch, exitCode: code) { fixture, client, path in
            await #expect(throws: APIError.self) { try await runJob(client) }
            #expect(await fixture.removed.count == 1)
            #expect(await fixture.phases == ["Running"])
            #expect(await fixture.reasons == ["IsolatedVM"])

            try await fixture.client(path).cleanIsolated("dev")
            #expect(await fixture.phases == ["Running", phase])
            #expect(await fixture.reasons == ["IsolatedVM", "ExitCode\(code)"])
            #expect(await fixture.removed.count == 1)
            #expect(await fixture.starts == 1)

            try await fixture.client(path).cleanIsolated("dev")
            #expect(await fixture.phases == ["Running", phase])
            #expect(await fixture.reasons == ["IsolatedVM", "ExitCode\(code)"])
            #expect(await fixture.removed.count == 1)
            #expect(await fixture.starts == 1)
        }
    }
}

@Test func kubernetesIsolatedVolumeSurvivesInterruptedCleanup() async throws {
    try await withJob(.failTerminalPatch, exitCode: 17) { fixture, client, path in
        _ = try await client.isolatedVolume("dev", action: .create("cache"))
        await #expect(throws: APIError.self) { try await volumeJob(client) }
        #expect(await fixture.removed.count == 1)
        #expect(await fixture.phases == ["Running"])
        #expect(await fixture.reasons == ["IsolatedVM"])
        let original = await fixture.disks
        #expect(original.count == 1)
        #expect(await fixture.diskDeletes == 0)

        let other = fixture.client(path)
        await #expect(throws: APIError.self) { try await other.isolatedVolume("dev", action: .delete("cache")) }
        #expect(await fixture.diskDeletes == 0)
        #expect(await fixture.disks == original)

        try await other.cleanIsolated("dev")
        #expect(await fixture.phases == ["Running", "Failed"])
        #expect(await fixture.reasons == ["IsolatedVM", "ExitCode17"])
        #expect(await fixture.removed.count == 1)
        #expect(await fixture.starts == 1)
        #expect(await fixture.disks == original)

        try await other.cleanIsolated("dev")
        #expect(await fixture.phases == ["Running", "Failed"])
        #expect(await fixture.reasons == ["IsolatedVM", "ExitCode17"])
        #expect(await fixture.removed.count == 1)
        #expect(await fixture.starts == 1)
        #expect(await fixture.disks == original)

        _ = try await other.isolatedVolume("dev", action: .delete("cache"))
        #expect(await fixture.diskDeletes == 1)
        #expect(await fixture.disks.isEmpty)
    }
}

@Test func kubernetesIsolatedRefusesChangedPod() async throws {
    for fault in [JobFixture.Fault.replacePod, .changeImage, .attached, .wrongCommand] {
        try await withJob(fault) { fixture, client, _ in
            await #expect(throws: APIError.self) { try await runJob(client) }
            #expect(await fixture.starts == 0)
            #expect(await fixture.removed.count == 1)
            if fault == .replacePod { #expect(await fixture.phases.isEmpty) }
        }
    }
}

@Test func kubernetesIsolatedRechecksVMBeforeBootstrap() async throws {
    try await withJob(.replaceDuringPodCheck) { fixture, client, _ in
        await #expect(throws: APIError.self) { try await runJob(client) }
        #expect(await fixture.podGets == 1)
        #expect(await fixture.starts == 0)
        #expect(await fixture.phases.isEmpty)
        #expect(await fixture.removed.isEmpty)
    }
}

@Test func kubernetesIsolatedRejectsUnsafeCreatedPod() async throws {
    for fault in [JobFixture.Fault.injectRuntimeClass, .replaceScheduler, .dropSchedulingGates] {
        try await withJob(fault) { fixture, client, _ in
            await #expect(throws: APIError.self) { try await runJob(client) }
            #expect(await fixture.pod != .null)
            #expect(await fixture.creates == 0)
            #expect(await fixture.starts == 0)
            #expect(await fixture.podGets == 0)
            #expect(await fixture.removed.isEmpty)
            let record = try client.record("dev")
            #expect(record.isolated == nil)
        }
    }
}

@Test func kubernetesIsolatedLostRepliesNeverReplay() async throws {
    try await withJob(.loseStart) { fixture, client, _ in
        await #expect(throws: APIError.self) { try await runJob(client) }
        #expect(await fixture.starts == 1)
        #expect(await fixture.removed.count == 1)
    }
    try await withJob(.loseCreate) { fixture, client, _ in
        await #expect(throws: APIError.self) { try await runJob(client) }
        await #expect(throws: APIError.self) { try await client.cleanIsolated("dev") }
        #expect(await fixture.starts == 0)
        #expect(await fixture.removed.isEmpty)
    }
}

private func execJob(_ client: Kubernetes, pod: String = "sample", command: [String] = ["/bin/echo", "a b", "--flag"])
    async throws -> Int32
{
    try await client.isolatedExec(
        "dev", pod: pod, command: command, stdin: nil, stdout: .nullDevice, stderr: .nullDevice)
}

@Test func kubernetesIsolatedForwardPinsOriginalJob() async throws {
    try await withJob(.block) { fixture, client, path in
        let task = Task { try await runJob(client) }
        defer { task.cancel() }
        try await eventually { await fixture.phases == ["Running"] }
        let other = fixture.client(path, exec: JobExec(.normal))
        for mapping in ["0:80", "1:0", "0.0.0.0:8000:80", ":65536", ":80/udp", ":-3"] {
            await #expect(throws: APIError.self) {
                try await other.isolatedForward("dev", pod: "sample", ports: mapping) { _ in Issue.record("bound") }
            }
        }
        let (ports, sink) = AsyncStream<Int>.makeStream()
        let forward = Task {
            defer { sink.finish() }
            try await other.isolatedForward("dev", pod: "sample", ports: ":8080") { line in
                if let match = line.firstMatch(of: #/^127\.0\.0\.1:([0-9]+) -> /#), let port = Int(match.1) {
                    sink.yield(port)
                }
            }
        }
        defer { forward.cancel() }
        let port = try #require(await ports.first { _ in true })
        let saved = try client.load()
        var changed = saved
        let old = try #require(saved["dev"]?.isolated)
        changed["dev"]?.isolated = IsolatedPod(name: old.name, uid: UUID(), nonce: UUID(), image: old.image)
        try client.save(changed)
        if let fd = try? connected(port) { close(fd) }
        await #expect(throws: APIError.self) { try await forward.value }
        if let probe = try? connected(port) {
            defer { close(probe) }
            var local = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let result = withUnsafeMutablePointer(to: &local) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(probe, $0, &size) }
            }
            let source = result == 0 ? Int(UInt16(bigEndian: local.sin_port)) : -1
            Issue.record("Unexpected connection after isolated forward closed: 127.0.0.1:\(source) → 127.0.0.1:\(port)")
        }
        #expect(await fixture.execCreates == 0)
        try client.save(saved)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

@Test func kubernetesIsolatedExecGuardsAndExitCode() async throws {
    try await withJob(.block) { fixture, client, path in
        let task = Task { try await runJob(client) }
        defer { task.cancel() }
        try await eventually { await fixture.phases == ["Running"] }
        let process = JobExec(.normal)
        let other = fixture.client(path, exec: process)
        for command in [[], ["sh"], ["/bin/echo", "a\0b"]] {
            await #expect(throws: APIError.self) { try await execJob(other, command: command) }
        }
        await #expect(throws: APIError.self) { try await execJob(other, pod: "wrong") }
        let original = await fixture.pod
        var changed = original
        changed["metadata"]["uid"] = .string(UUID().uuidString)
        await fixture.setPod(changed)
        await #expect(throws: APIError.self) { try await execJob(other) }
        await fixture.setPod(original)
        #expect(await fixture.execCreates == 0)
        #expect(try await execJob(other) == 23)
        #expect(await process.starts == 1)
        #expect(await process.kills == 0)
        #expect(await fixture.phases == ["Running"])
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        await #expect(throws: APIError.self) { try await execJob(other) }
        #expect(await fixture.execCreates == 1)
    }
}

@Test func kubernetesIsolatedExecRejectsAbandonedRunner() async throws {
    try await withJob(.block) { fixture, client, path in
        let task = Task { try await runJob(client) }
        defer { task.cancel() }
        try await eventually { await fixture.phases == ["Running"] }
        let original = try client.load()
        let pod = await fixture.pod
        let live = await fixture.cluster.live
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        // Restore Running evidence without a foreground process holding the lease.
        try client.save(original)
        await fixture.cluster.replace(live)
        await fixture.setPod(pod)
        let other = fixture.client(path, exec: JobExec(.normal))
        await #expect(throws: APIError.self) { try await execJob(other) }
        // Simulate isolated-clean holding the normal job lease before it can update state.
        let lease = other.directory.appendingPathComponent(try other.record("dev").id + ".job-lock").path
        let fd = open(lease, O_RDWR | O_NOFOLLOW)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        await #expect(throws: APIError.self) { try await execJob(other) }
        #expect(await fixture.execCreates == 0)
        try #require(flock(fd, LOCK_UN) == 0)
        try await other.cleanIsolated("dev")
    }
}

@Test func kubernetesIsolatedExecNeverReplaysOrStopsJob() async throws {
    try await withJob(.block) { fixture, client, path in
        let task = Task { try await runJob(client) }
        defer { task.cancel() }
        try await eventually { await fixture.phases == ["Running"] }
        let live = await fixture.cluster.live
        let replaced = JobExec(.replaceVM)
        await #expect(throws: APIError.self) { try await execJob(fixture.client(path, exec: replaced)) }
        #expect(await replaced.starts == 0)
        #expect(await replaced.kills == 0)
        await fixture.cluster.replace(live)
        let lost = JobExec(.lostStart)
        await #expect(throws: APIError.self) { try await execJob(fixture.client(path, exec: lost)) }
        #expect(await lost.starts == 1)
        #expect(await lost.kills == 1)
        let child = JobExec(.block)
        let session = Task { try await execJob(fixture.client(path, exec: child)) }
        defer { session.cancel() }
        try await eventually { await child.waits == 1 }
        session.cancel()
        await #expect(throws: CancellationError.self) { try await session.value }
        #expect(await child.kills == 1)
        #expect(await fixture.execCreates == 3)
        #expect(await fixture.removed.isEmpty)
        #expect(await fixture.phases == ["Running"])
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await fixture.removed.count == 1)
    }
}

@Test func kubernetesIsolatedLogsSnapshotAndOwnership() async throws {
    try await withJob(.block) { fixture, client, path in
        let task = Task { try await runJob(client) }
        defer { task.cancel() }
        try await eventually { await fixture.phases == ["Running"] }
        let other = fixture.client(path)
        let output = Mutex(Data())
        let bytes = Data([97, 10, 98, 10, 0, 255])
        try bytes.write(to: URL(fileURLWithPath: path + "/output"))
        for (pod, tail) in [("other", 1), ("sample", -1)] {
            await #expect(throws: APIError.self) {
                try await other.isolatedLogs("dev", pod: pod, tail: tail, follow: false) { _ in Issue.record("leak") }
            }
        }
        #expect(await fixture.logOpens == 0)
        for tail in [nil, 0, 1, 2] as [Int?] {
            try await other.isolatedLogs("dev", pod: "sample", tail: tail, follow: false) { data in
                output.withLock { $0.append(data) }
            }
            let result = output.withLock { value in
                defer { value.removeAll() }
                return value
            }
            #expect(result == bytes.suffix((tail ?? 3) * 2))
        }
        let pod = await fixture.pod
        var changed = pod
        var container = try #require(changed["spec"]["containers"].array.first)
        container["image"] = "other"
        changed["spec"]["containers"] = .array([container])
        await fixture.setPod(changed)
        await #expect(throws: APIError.self) {
            try await other.isolatedLogs("dev", pod: "sample", tail: nil, follow: false) { _ in Issue.record("leak") }
        }
        await fixture.setPod(pod)
        await fixture.replaceDuringOpen()
        let original = await fixture.cluster.live
        await #expect(throws: APIError.self) {
            try await other.isolatedLogs("dev", pod: "sample", tail: nil, follow: false) { _ in Issue.record("leak") }
        }
        #expect(await fixture.logOpens == 5)
        await fixture.cluster.replace(original)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await fixture.removed.count == 1)
    }
}

@Test func kubernetesIsolatedLogsFollowEndsWithOriginalJob() async throws {
    try await withJob(.block) { fixture, client, path in
        let task = Task { try await runJob(client) }
        defer { task.cancel() }
        try await eventually { await fixture.phases == ["Running"] }
        let url = URL(fileURLWithPath: path + "/output")
        try Data("initial\n".utf8).write(to: url)
        let output = Mutex(Data())
        let follower = Task {
            try await client.isolatedLogs("dev", pod: "sample", tail: nil, follow: true) { data in
                output.withLock { $0.append(data) }
            }
        }
        defer { follower.cancel() }
        try await eventually { output.withLock { $0 } == Data("initial\n".utf8) }
        let file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
        try file.write(contentsOf: Data("more".utf8))
        try file.close()
        try await eventually { output.withLock { $0 } == Data("initial\nmore".utf8) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try await withTimeout(.seconds(5)) { try await follower.value }
        #expect(await fixture.logOpens == 1)
        #expect(await fixture.removed.count == 1)
    }
}

@Test func kubernetesIsolatedLeaseAndCancellation() async throws {
    try await withJob(.block) { fixture, client, path in
        let task = Task { try await runJob(client) }
        defer { task.cancel() }
        try await eventually { await fixture.phases == ["Running"] }
        let other = fixture.client(path)
        await #expect(throws: APIError.self) { try await other.cleanIsolated("dev") }
        await #expect(throws: APIError.self) { try await runJob(other) }
        await #expect(throws: APIError.self) { try await other.run(.delete("dev")) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await fixture.reasons == ["IsolatedVM", "Interrupted"])
        #expect(await fixture.removed.count == 1)
    }
}

@Test func kubernetesIsolatedRecoveryRejectsReplacementVM() async throws {
    try await withJob(.failCleanup) { fixture, client, path in
        await #expect(throws: APIError.self) { try await runJob(client) }
        let reopened = fixture.client(path)
        let job = try #require(try reopened.record("dev").isolated)
        let live = await fixture.cluster.live
        var changed = live
        changed.nodes[job.vm]?.jobLabel = "other"
        await fixture.cluster.replace(changed)
        await #expect(throws: APIError.self) { try await reopened.cleanIsolated("dev") }
        changed.nodes[job.vm] = .init(created: .distantFuture, isCluster: false, jobLabel: job.owner)
        await fixture.cluster.replace(changed)
        await #expect(throws: APIError.self) { try await reopened.cleanIsolated("dev") }
        #expect(await fixture.removed.isEmpty)
        await fixture.cluster.replace(live)
        try await reopened.cleanIsolated("dev")
        #expect(await fixture.reasons == ["IsolatedVM", "ExitCode17"])
        #expect(await fixture.removed == [job.vm])
        #expect(await fixture.starts == 1)
    }
}
