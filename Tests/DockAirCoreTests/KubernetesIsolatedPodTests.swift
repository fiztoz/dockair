import Foundation
import Synchronization
import Testing

@testable import DockAirCore

private actor JobFixture: RuntimeProcess {
    enum Fault {
        case none, replacePod, changeImage, attached, wrongCommand, loseCreate, loseStart, block, failCleanup
        case failTerminalPatch, loseTerminalReply
    }
    let cluster = ClusterFixture()
    let uid = UUID().uuidString.lowercased()
    var pod = JSON.null
    var job: IsolatedPod?
    var starts = 0
    var logOpens = 0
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

    nonisolated func client(_ path: String) -> Kubernetes {
        var adapter = cluster.client(path).runtime
        adapter.kubectl = { args, input, _, _ in try await self.kube(args, input) }
        adapter.podVM = PodVMRuntime(
            create: { job, _, command, _ in try await self.create(job, command) },
            start: { id in try await self.start(id) }, remove: { id in try await self.remove(id) },
            logs: { id in try await self.openLogs(id, path) })
        return Kubernetes(directory: path, runtime: adapter)
    }

    func kube(_ args: [String], _ input: Data?) throws -> Data {
        switch args.first {
        case "create":
            pod = try JSON.decode(#require(input))
            #expect(pod["spec"]["schedulingGates"] == [["name": "dockair.local/isolated"]])
            #expect(pod["spec"]["schedulerName"] == "dockair-isolated")
            #expect(pod["spec"]["automountServiceAccountToken"] == false)
            pod["metadata"]["uid"] = .string(uid)
        case "get":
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
        self.job = job
        #expect(job.uid.uuidString.lowercased() == uid)
        var live = await cluster.live
        live.nodes[job.vm] = .init(created: Date(), isCluster: false, status: .stopped, jobLabel: job.owner)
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
