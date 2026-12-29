import ContainerAPIClient
import Darwin
import Foundation

/// An explicit local job, never a listener for workloads submitted by other Kubernetes users.
struct IsolatedPod: Codable, Sendable {
    static let label = "io.dockair.isolated-pod"
    let name: String
    let uid: UUID
    let nonce: UUID
    var created: Date?
    var exitCode: Int32?
    var image: String?
    var volume: IsolatedVolume?
    var vm: String { "dockair-job-" + nonce.uuidString.lowercased() }
    var owner: String { uid.uuidString.lowercased() + "." + nonce.uuidString.lowercased() }

    func matches(_ node: KubernetesRuntime.Node) -> Bool {
        !node.isCluster && node.jobLabel == owner && created == node.created
    }

    static func manifest(_ name: String, image: String, command: [String]) throws -> JSON {
        guard name.utf8.count <= 63, name.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]*[a-z0-9])?/) != nil,
            image.wholeMatch(of: /[a-z0-9][a-zA-Z0-9.:_@\/-]*/) != nil,
            command.first?.hasPrefix("/") == true, command.allSatisfy({ !$0.utf8.contains(0) })
        else { throw invalid("expected a Pod DNS label, an image reference and an absolute guest command") }
        let container: JSON = [
            "name": "job", "image": .string(image), "imagePullPolicy": "Never",
            "command": .strings(command),
        ]
        let spec: JSON = [
            "schedulerName": "dockair-isolated", "restartPolicy": "Never",
            "schedulingGates": [["name": "dockair.local/isolated"]], "automountServiceAccountToken": false,
            "enableServiceLinks": false, "containers": [container],
        ]
        return [
            "apiVersion": "v1", "kind": "Pod", "metadata": ["name": .string(name), "namespace": "default"],
            "spec": spec,
        ]
    }

    func verify(_ pod: JSON, against manifest: JSON) throws {
        let spec = pod["spec"]
        let expected = manifest["spec"]["containers"].array.first
        guard UUID(uuidString: pod["metadata"]["uid"].string) == uid, pod["metadata"]["name"].string == name,
            pod["metadata"]["namespace"] == "default", pod["metadata"]["deletionTimestamp"] == .null,
            spec["schedulerName"] == "dockair-isolated", spec["nodeName"].string.isEmpty,
            spec["runtimeClassName"] == .null,
            spec["schedulingGates"] == [["name": "dockair.local/isolated"]],
            spec["automountServiceAccountToken"] == false, spec["containers"].array.count == 1,
            let container = spec["containers"].array.first, let expected,
            container["name"] == expected["name"], container["image"] == expected["image"],
            container["command"] == expected["command"], container["args"].array.isEmpty,
            container["imagePullPolicy"] == "Never", spec["restartPolicy"] == "Never",
            spec["volumes"].array.isEmpty, spec["initContainers"].array.isEmpty,
            spec["ephemeralContainers"].array.isEmpty
        else { throw conflict("isolated Pod was changed, bound or deleted") }
    }
}

struct PodVMRuntime: Sendable {
    var create: @Sendable (IsolatedPod, String, [String], String) async throws -> Void
    var start: @Sendable (IsolatedPod) async throws -> any RuntimeProcess
    var remove: @Sendable (String) async throws -> Void
    var logs: @Sendable (String) async throws -> FileHandle = NativeRuntime.openLogs
    var prepareExec: (@Sendable (IsolatedPod, IsolatedExecRequest) async throws -> any IsolatedExecProcess)?

    static func apple(_ runner: @escaping @Sendable (String) async throws -> ProcessRunner) -> Self {
        Self(
            create: { job, image, command, root in
                var args = [
                    "create", "--name", job.vm, "--network", "none", "--no-dns", "--cpus", "1",
                    "--memory", "512m", "--label", IsolatedPod.label + "=" + job.owner, "--entrypoint", command[0],
                ]
                if let disk = job.volume { args += ["--volume", disk.id + ":/data"] }
                args.append(image)
                let result = try await runner(root).run(args + command.dropFirst(), timeout: .seconds(180))
                guard result.code == 0 else { throw APIError(502, "isolated VM creation failed (exit \(result.code))") }
            },
            start: { job in
                let id = job.vm
                let client = ContainerClient()
                let initProcess = try await client.bootstrap(
                    id: id,
                    stdio: xpcTransferStdio([nil, .standardOutput, .standardError]))
                let snapshot = try await client.get(id: id)
                guard snapshot.id == id, snapshot.configuration.creationDate == job.created,
                    snapshot.configuration.labels[IsolatedPod.label] == job.owner
                else { throw conflict("isolated VM changed during bootstrap") }
                try Task.checkCancellation()
                let process = NativeProcess(containerID: id, processID: initProcess.id)
                try await process.start()
                return process
            }, remove: { id in try await ContainerClient().delete(id: id, force: true) },
            prepareExec: IsolatedExecRequest.apple)
    }
}

extension Kubernetes {
    /// Unlike the job lease, this lock is never held by isolated-clean.
    func runnerLock(_ record: Record) -> String {
        directory.appendingPathComponent(record.id + ".runner-lock").path
    }

    private func lease(_ record: Record, runnerOnly: Bool = false) throws -> Int32 {
        let path = runnerOnly ? runnerLock(record) : directory.appendingPathComponent(record.id + ".job-lock").path
        let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw invalid("could not open the isolated job lease") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw conflict("an isolated job is active; interrupt the original command first")
        }
        return fd
    }

    public func isolatedRun(
        _ name: String, pod: String, image: String, command: [String], volume: String? = nil
    ) async throws -> Int32 {
        let manifest = try IsolatedPod.manifest(pod, image: image, command: command)
        try prepare()
        let original = try record(name)
        let fd = try lease(original)
        defer { unlockAndClose(fd) }
        guard let vm = runtime.podVM else { throw unsupported("isolated jobs") }
        let job: IsolatedPod = try await exclusive {
            var records = try load()
            let live = try await runtime.inventory()
            guard let record = records[name], record.uuid == original.uuid, record.isolated == nil,
                record.owned(live), record.state(live) == "running"
            else { throw conflict("expected an owned running cluster without a pending isolated job") }
            var disk: IsolatedVolume?
            if let volume {
                guard let saved = record.volumes?[volume], saved.name == volume else {
                    throw missing("isolated volume", volume)
                }
                try await verifyVolume(saved, record, live)
                disk = saved
            }
            let data = try await runtime.kubectl(
                ["create", "-f", "-", "-o", "json"], manifest.data(), record.id, record.root)
            let result = try JSON.decode(data)
            guard let uid = UUID(uuidString: result["metadata"]["uid"].string) else { throw invalid("missing Pod UID") }
            let job = IsolatedPod(name: pod, uid: uid, nonce: UUID(), image: image, volume: disk)
            try job.verify(result, against: manifest)
            guard live.absent(job.vm) else { throw conflict("isolated VM name collision") }
            records[name]?.isolated = job
            try save(records)
            return job
        }
        let code: Int32
        do {
            try Task.checkCancellation()
            if let disk = job.volume {
                try await verifyVolume(disk, original, runtime.inventory())
            }
            try await vm.create(job, image, command, original.root)
            let owned: IsolatedPod = try await exclusive {
                var records = try load()
                let inventory = try await runtime.inventory()
                guard records[name]?.isolated?.nonce == job.nonce, original.owned(inventory),
                    let node = inventory.nodes[job.vm], !node.isCluster, node.jobLabel == job.owner,
                    node.status == .stopped
                else { throw conflict("could not verify the new isolated VM") }
                var confirmed = job
                confirmed.created = node.created
                records[name]?.isolated = confirmed
                try save(records)
                return confirmed
            }
            try await checkIsolatedPod(original, owned, manifest)
            try Task.checkCancellation()
            // Cleanup also holds the job lease. Only the foreground runner holds this second
            // lock, and it releases it before either successful or interrupted cleanup.
            let runner = try lease(original, runnerOnly: true)
            defer { unlockAndClose(runner) }
            // Pod admission and the runner lease can take time. Don't bootstrap from the earlier inventory.
            try await checkIsolatedVM(original, owned, manifest, beforeStart: true)
            try Task.checkCancellation()
            let process = try await vm.start(owned)
            try await report(original, owned, phase: "Running", reason: "IsolatedVM")
            code = try await withThrowingTaskGroup(of: Int32.self) { group in
                group.addTask { try await process.wait() }
                group.addTask {
                    while true {
                        try await Task.sleep(for: .seconds(2))
                        try await checkIsolatedPod(original, owned, manifest)
                    }
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else { throw CancellationError() }
                return result
            }
        } catch {
            // Cancellation must not cancel the identity checks or cleanup itself.
            try await Task.detached { try await self.reap(name, original, job, code: nil) }.value
            throw error
        }
        try await Task.detached { try await self.reap(name, original, job, code: code) }.value
        return code
    }

    private func checkIsolatedVM(
        _ record: Record, _ job: IsolatedPod, _ manifest: JSON, beforeStart: Bool = false
    ) async throws {
        let live = try await runtime.inventory()
        guard record.owned(live), let node = live.nodes[job.vm], job.matches(node),
            !beforeStart || node.status == .stopped
        else {
            throw conflict("isolated VM or cluster changed")
        }
        try await verifyMount(job, record, live)
        guard let command = node.offlineCommand, let expected = manifest["spec"]["containers"].array.first,
            JSON.strings(command) == expected["command"]
        else { throw conflict("isolated VM has unexpected attachments, runtime or guest command") }
    }

    private func checkIsolatedPod(_ record: Record, _ job: IsolatedPod, _ manifest: JSON) async throws {
        try await checkIsolatedVM(record, job, manifest)
        let query = ["get", "pod/" + job.name, "-n", "default", "-o", "json"]
        let pod = try JSON.decode(await runtime.kubectl(query, nil, record.id, record.root))
        try job.verify(pod, against: manifest)
    }

    private func report(_ record: Record, _ job: IsolatedPod, phase: String, reason: String) async throws {
        // Test and update in one API request. Never patch a new Pod that reused a deleted Pod's name.
        let patch: JSON = [
            ["op": "test", "path": "/metadata/uid", "value": .string(job.uid.uuidString.lowercased())],
            ["op": "add", "path": "/status/phase", "value": .string(phase)],
            ["op": "add", "path": "/status/reason", "value": .string(reason)],
            ["op": "add", "path": "/status/message", "value": .string("DockAir offline VM: " + job.vm)],
        ]
        // kubectl parses -p as YAML first and rejects JSON's optional escaped slashes.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let args = [
            "patch", "pod/" + job.name, "-n", "default", "--subresource=status", "--type=json", "-p",
            String(decoding: try encoder.encode(patch), as: UTF8.self),
        ]
        _ = try await runtime.kubectl(args, nil, record.id, record.root)
    }

    public func isolatedLogs(
        _ name: String, pod: String, tail: Int?, follow: Bool, write: @Sendable (Data) throws -> Void
    ) async throws {
        if let tail, tail < 0 { throw invalid("tail must be a nonnegative line count") }
        try prepare(readOnly: true)
        let original = try record(name)
        guard let job = original.isolated, job.name == pod, job.created != nil, let vm = runtime.podVM else {
            throw conflict("expected an active isolated job for this Pod")
        }
        // Only the initial open uses a VM name. Recheck both sides of that lookup before
        // emitting anything; never reopen by name, even after the original file is unlinked.
        guard try await activeJob(name, original, job) else { throw conflict("isolated job is not running") }
        let handle = try await vm.logs(job.vm)
        defer { try? handle.close() }
        guard try await activeJob(name, original, job) else {
            throw conflict("isolated job ended while opening logs")
        }
        let reader = ContainerLogReader(handle: handle, separated: false)
        try reader.seek(lines: tail, snapshot: !follow)
        var nextCheck = ContinuousClock.now + .seconds(2)
        var drain = false
        while true {
            try Task.checkCancellation()
            if follow, !drain, ContinuousClock.now >= nextCheck {
                drain = try await !activeJob(name, original, job)
                nextCheck = .now + .seconds(2)
            }
            if let chunk = try await reader.next() {
                try write(chunk.data)
            } else if follow && !drain {
                try await Task.sleep(for: .milliseconds(100))
            } else {
                return
            }
        }
    }

    func activeJob(_ name: String, _ original: Record, _ job: IsolatedPod) async throws -> Bool {
        try Task.checkCancellation()
        let current = try record(name)
        guard current.uuid == original.uuid else { throw conflict("isolated job cluster changed") }
        guard let saved = current.isolated else { return false }
        guard saved.nonce == job.nonce, saved.uid == job.uid, saved.created == job.created,
            saved.name == job.name, saved.volume == job.volume, let image = job.image, saved.image == image
        else {
            throw conflict("isolated job receipt changed")
        }
        let live = try await runtime.inventory()
        guard original.owned(live) else { throw conflict("isolated job cluster ownership changed") }
        guard let node = live.nodes[job.vm] else {
            guard live.absent(job.vm) else { throw conflict("isolated VM changed") }
            return false
        }
        guard job.matches(node), let command = node.offlineCommand else { throw conflict("isolated VM changed") }
        guard node.status == .running else { return false }
        try await verifyMount(job, current, live)
        let query = ["get", "pod/" + job.name, "-n", "default", "-o", "json"]
        let pod = try JSON.decode(await runtime.kubectl(query, nil, original.id, original.root))
        let manifest = try IsolatedPod.manifest(job.name, image: image, command: command)
        try job.verify(pod, against: manifest)
        guard pod["status"]["phase"] == "Running" else { return false }
        return true
    }

    public func cleanIsolated(_ name: String) async throws {
        try prepare()
        let original = try record(name)
        let fd = try lease(original)
        defer { unlockAndClose(fd) }
        if let job = original.isolated { try await reap(name, original, job, code: nil) }
    }

    private func reap(_ name: String, _ original: Record, _ expected: IsolatedPod, code: Int32?) async throws {
        try await exclusive {
            var records = try load()
            guard let record = records[name], record.uuid == original.uuid, let job = record.isolated,
                job.nonce == expected.nonce, job.uid == expected.uid, job.name == expected.name, let vm = runtime.podVM
            else { throw conflict("isolated job receipt changed") }
            // The VM may be gone by the next cleanup attempt. Save the observed
            // result before even reading inventory, which can itself fail.
            if let code {
                records[name]?.isolated?.exitCode = code
                try save(records)
            }
            let result = code ?? job.exitCode
            let live = try await runtime.inventory()
            guard record.owned(live) else { throw conflict("isolated job cluster ownership changed") }
            if let node = live.nodes[job.vm] {
                guard job.matches(node) else { throw conflict("refusing to delete an unverified VM: \(job.vm)") }
                try await vm.remove(job.vm)
            }
            let after = try await runtime.inventory()
            guard record.owned(after), after.absent(job.vm) else { throw conflict("isolated VM removal not confirmed") }
            let reason = result.map { "ExitCode\($0)" } ?? "Interrupted"
            let query = ["get", "pod/" + job.name, "-n", "default", "-o", "json"]
            do {
                let pod = try JSON.decode(await runtime.kubectl(query, nil, record.id, record.root))
                if UUID(uuidString: pod["metadata"]["uid"].string) == job.uid,
                    !["Succeeded", "Failed"].contains(pod["status"]["phase"].string)
                {
                    try await report(record, job, phase: result == 0 ? "Succeeded" : "Failed", reason: reason)
                }
            } catch let error as APIError where error.status == 404 {
                // Already deleted by the user.
            }
            records[name]?.isolated = nil
            try save(records)
        }
    }
}
