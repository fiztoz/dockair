import Foundation

func validateRestartPolicy(_ policy: JSON) throws {
    try checkFields(policy, allowed: ["Name", "MaximumRetryCount"])
    try validateTypes(policy, strings: ["Name"], ints: ["MaximumRetryCount"])
    guard ["", "no", "always", "unless-stopped", "on-failure"].contains(policy["Name"].string) else {
        throw invalid("invalid restart policy")
    }
    let retries = policy["MaximumRetryCount"].int
    guard (0...Int64(Int32.max)).contains(retries), retries == 0 || policy["Name"].string == "on-failure" else {
        throw invalid("MaximumRetryCount is valid only for on-failure and must be nonnegative")
    }
}

func restartAfterExit(_ record: ContainerRecord, code: Int32) -> Bool {
    guard !record.manuallyStopped else { return false }
    let policy = record.config["HostConfig"]["RestartPolicy"]
    switch policy["Name"].string {
    case "always", "unless-stopped": return true
    case "on-failure":
        let maximum = policy["MaximumRetryCount"].int
        return code != 0 && (maximum == 0 || record.restartCount < maximum)
    default: return false
    }
}

extension Gateway {
    /// Called with the mutation gate held. Only owned, previously started VMs
    /// can be restarted; missing resources and missed exit codes are not guessed.
    func supervise(_ native: [String: JSON]) async {
        if startupSupervision == nil { startupSupervision = Set(store.snapshot().containers.keys) }
        for original in store.snapshot().containers.values {
            guard !closing, !Task.isCancelled else { return }
            guard let current = native[original.runtimeName],
                current["configuration"]["labels"]["io.dockair.id"].string == original.id
            else { continue }
            var record = original
            let startup = startupSupervision?.contains(record.id) == true
            let undated = undatedNativeStop(record, current)
            let sameStart = current["status"]["startedDate"].optionalString == record.observedStart
            let interrupted =
                undated && evaluatedUndatedRuns[record.id] != record.runID
                && record.runID.flatMap { observedExits.failure($0) } != nil
            if startup || interrupted {
                let policy = record.config["HostConfig"]["RestartPolicy"]["Name"].string
                if startup && policy == "always" { record.manuallyStopped = false }
                let confirmedExit = record.exitCode != nil && sameStart
                record.restartPending =
                    record.observedStart != nil && (sameStart || undated)
                    && (containerState(current) != "running" || confirmedExit)
                    && !record.manuallyStopped && (policy == "always" || policy == "unless-stopped")
                do {
                    if record.manuallyStopped != original.manuallyStopped
                        || record.restartPending != original.restartPending
                    {
                        let updated = record
                        try store.update { $0.containers[record.id] = updated }
                    }
                } catch { continue }
                if undated { evaluatedUndatedRuns[record.id] = record.runID }
                startupSupervision?.remove(record.id)
            }
            guard record.restartPending, !record.manuallyStopped,
                containerState(current) != "running", monitors[record.id] == nil
            else { continue }
            // External starts must be reconciled, never overwritten by an old retry.
            guard undated || sameStart else { continue }
            if !restartAfterExit(record, code: record.exitCode ?? 1) {
                try? store.update { $0.containers[record.id]?.restartPending = false }
                restartDeadlines.removeValue(forKey: record.id)
                continue
            }
            if restartDeadlines[record.id] == nil { scheduleRestart(record) }
            guard let deadline = restartDeadlines[record.id], Date() >= deadline else { continue }
            do {
                record.restartCount = min(record.restartCount + 1, Int(Int32.max))
                let attempt = record
                try store.update { $0.containers[record.id] = attempt }
                try await startContainer(record, automatic: true)
                restartDeadlines.removeValue(forKey: record.id)
                emit("container", "start", record.id, labels: record.eventAttributes)
            } catch {
                // A successful native start with failed persistence still has an
                // observer; do not count it as another attempted native launch.
                if monitors[record.id] == nil {
                    if !restartAfterExit(record, code: 1) {
                        try? store.update { $0.containers[record.id]?.restartPending = false }
                        restartDeadlines.removeValue(forKey: record.id)
                    } else {
                        scheduleRestart(record, failedStart: true)
                    }
                }
                FileHandle.standardError.write(Data("DockAir: restart of \(record.name) failed: \(error)\n".utf8))
            }
        }
    }

    func scheduleRestart(_ record: ContainerRecord, failedStart: Bool = false) {
        let duration = (parsedDate(record.finishedAt ?? "") ?? Date()).timeIntervalSince(
            parsedDate(record.observedStart ?? "") ?? Date())
        let previous = !failedStart && duration >= 10 ? 0 : restartBackoff[record.id] ?? 0
        let delay = min(60, max(0.1, previous * 2))
        restartBackoff[record.id] = delay
        restartDeadlines[record.id] = Date().addingTimeInterval(delay)
    }

    func setManualStop(_ record: ContainerRecord) throws {
        try store.update {
            $0.containers[record.id]?.manuallyStopped = true
            $0.containers[record.id]?.restartPending = false
        }
        restartDeadlines.removeValue(forKey: record.id)
    }

    func startContainer(_ initial: ContainerRecord, automatic: Bool = false) async throws {
        let record: ContainerRecord
        if initial.networkReplacementCleanup != nil {
            try await finishNetworkReplacement(initial.id)
            record = try store.container(initial.id)
        } else {
            record = initial
        }
        try await verifyMultipleNetworkOwnership(containerNetworkNames(record))
        try await checkExclusiveVolumes(record)
        let runID = newID()
        let console = try await consoleForStart(record)
        let process: any RuntimeProcess
        do {
            if let path = record.serviceDNSPath {
                guard
                    let network = primaryServiceDNSNetwork(record, networks: store.snapshot().networks)
                else { throw conflict("service DNS network is missing") }
                guard path == (try serviceDNSDirectory(network["ID"].string)) + "/" + record.id + ".resolv" else {
                    throw invalid("unexpected service DNS file path")
                }
                _ = try await prepareServiceDNS(record, network: network)
            } else {
                try await ensureManagedNetworkAnchors(record)
            }
            if let hosts = record.hostsPath {
                guard hosts == store.directory + "/hosts/" + record.id else {
                    throw invalid("unexpected hosts file path")
                }
                try await writeHostsFile(hosts, record: record)
            }
            if anchorDefaultNetwork && containerNetworkNames(record).contains("default") {
                try checkDefaultBridgeAvailability(try await runtime.containers())
            }
            do {
                if let logCollector, !record.config["Tty"].bool {
                    let capture = try await WorkloadLog.capture(
                        directory: store.directory, id: record.id, executable: logCollector)
                    defer { capture.close() }
                    process = try await runtime.start(
                        record.runtimeName, stdin: console.stdin, stdout: capture.stdout, stderr: capture.stderr)
                } else {
                    process = try await runtime.start(record.runtimeName, stdin: console.stdin)
                }
            } catch {
                throw publishedPortConflict(error, config: record.config) ?? error
            }
            if let hosts = record.hostsPath {
                // The process is already running; a failed update must not fail the start.
                do {
                    try writeStartedHostsFile(
                        hosts, record: record, native: try await runtime.container(record.runtimeName))
                } catch {
                    FileHandle.standardError.write(
                        Data("DockAir: hosts file self record for \(record.name): \(error)\n".utf8))
                }
            }
            await console.connected(process)
        } catch {
            await console.finish(error: error)
            throw error
        }
        let started = try? await runtime.container(record.runtimeName)["status"]["startedDate"].optionalString
        var next = record
        next.runID = runID
        next.observedStart = started
        next.streamLogStart = logCollector != nil && !record.config["Tty"].bool ? started : nil
        next.exitCode = nil
        next.finishedAt = nil
        next.terminalID = console.terminalID
        next.manuallyStopped = false
        next.restartPending = false
        next.restartCount = automatic ? record.restartCount : 0
        if !automatic {
            restartDeadlines.removeValue(forKey: record.id)
            restartBackoff.removeValue(forKey: record.id)
        }
        var persistError: (any Error)?
        do { try store.update { $0.containers[record.id] = next } } catch { persistError = error }
        observe(next, process: process, console: console, runID: runID, started: started)
        if let persistError { throw APIError(500, "container started but state could not be saved: \(persistError)") }
        if next.serviceDNSPath != nil { await publishServiceDNSRecords(next) }
    }
}

extension Gateway {
    /// Apple attaches an ext4 disk when a VM boots, and two Linux kernels must never mount
    /// the same filesystem. Several containers may reference one, but only one may run.
    /// Starts hold the mutation gate, so two cannot pass this check together.
    func checkExclusiveVolumes(_ record: ContainerRecord) async throws {
        let disks = Set(record.mounts.filter { $0.filesystem == "ext4" }.map(\.name))
        let others = store.snapshot().containers.values.filter { other in
            other.id != record.id && other.mounts.contains { $0.filesystem == "ext4" && disks.contains($0.name) }
        }
        guard !others.isEmpty else { return }
        let states = Dictionary(
            try await runtime.containers().map { ($0["id"].string, $0["status"]["state"].string) },
            uniquingKeysWith: { first, _ in first })
        for other in others.sorted(by: { $0.name < $1.name }) {
            guard let state = states[other.runtimeName], state != "stopped" else { continue }
            let volume = other.mounts.first { $0.filesystem == "ext4" && disks.contains($0.name) }?.name ?? ""
            throw conflict(
                "ext4 volume \(volume) is in use by running container \(other.name); stop it before starting \(record.name)"
            )
        }
    }
}
