import Foundation

extension Gateway {
    /// Apple 1.7.x exposes process waits, but no replayable lifecycle event feed.
    /// Snapshot reconciliation discovers owned runs; XPC waits supply exit codes.
    func startReconciliation() async {
        guard reconciliationTask == nil, !closing else { return }
        await reconcile()
        reconciliationTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                await self?.reconcile()
            }
        }
    }

    func reconcile() async {
        await mutations.acquire()
        defer { mutations.release() }
        guard !closing, !Task.isCancelled else { return }
        if let enginePodProject,
            !podHealthIDs.isEmpty
                || store.snapshot().enginePodContainers.values.contains(where: {
                    $0["project"].string == enginePodProject && !$0["removed"].bool
                        && HealthOptions($0["configuration"]) != nil
                })
        {
            _ = try? await podMembers()
        }
        let native: [String: JSON]
        do {
            native = Dictionary(
                try await runtime.containers().map { ($0["id"].string, $0) },
                uniquingKeysWith: { _, new in new })
        } catch {
            // An unavailable service is not evidence that its containers exited.
            return
        }
        for record in store.snapshot().containers.values {
            guard !closing, !Task.isCancelled else { return }
            if record.networkReplacementCleanup != nil {
                // The intent stays durable on transient native or filesystem failures.
                try? await finishNetworkReplacement(record.id)
            }
            let snapshot = native[record.runtimeName]
            let owned = snapshot?["configuration"]["labels"]["io.dockair.id"].string == record.id
            let started = snapshot?["status"]["startedDate"].optionalString
            if let run = monitorRunIDs[record.id],
                !owned || snapshot == nil || (monitorStarts[record.id] != nil && monitorStarts[record.id] != started)
            {
                monitors.removeValue(forKey: record.id)?.cancel()
                healthTasks.removeValue(forKey: record.id)?.cancel()
                monitorRunIDs.removeValue(forKey: record.id)
                monitorStarts.removeValue(forKey: record.id)
                observedExits.fail(run, message: "Native container was removed, replaced, or restarted while waiting.")
                if let console = consoles.removeValue(forKey: record.id) { await console.finish() }
            }
            guard owned, containerState(snapshot) == "running", let started else {
                if monitors[record.id] == nil, record.terminalID != nil {
                    ConsoleInput.remove(directory: store.directory, id: record.terminalID)
                }
                continue
            }
            guard monitors[record.id] == nil else { continue }
            // A native exit can be delivered just before its snapshot stops saying running.
            if record.observedStart == started, record.exitCode != nil { continue }
            do {
                let process = try await runtime.reconnect(record.runtimeName)
                let current = try await runtime.container(record.runtimeName)
                guard current["status"]["startedDate"].optionalString == started,
                    current["configuration"]["labels"]["io.dockair.id"].string == record.id,
                    containerState(current) == "running", !closing
                else { continue }
                let sameRun = record.observedStart == started
                let runID = sameRun ? record.runID ?? newID() : newID()
                if let old = consoles.removeValue(forKey: record.id) {
                    await old.finish(preservingTerminal: sameRun)
                }
                var console: ConsoleSession?
                if sameRun, record.config["Tty"].bool, record.config["OpenStdin"].bool, let id = record.terminalID {
                    console = try? ConsoleSession(openStdin: true, persistentDirectory: store.directory, recovering: id)
                }
                let restored = try console ?? ConsoleSession(openStdin: false)
                await restored.connected(process)
                consoles[record.id] = restored
                if !sameRun { ConsoleInput.remove(directory: store.directory, id: record.terminalID) }
                let terminalID = restored.terminalID
                do {
                    try store.update {
                        $0.containers[record.id]?.runID = runID
                        $0.containers[record.id]?.observedStart = started
                        $0.containers[record.id]?.exitCode = nil
                        $0.containers[record.id]?.finishedAt = nil
                        $0.containers[record.id]?.terminalID = terminalID
                        $0.containers[record.id]?.restartPending = false
                        if !sameRun { $0.containers[record.id]?.manuallyStopped = false }
                    }
                } catch {
                    FileHandle.standardError.write(Data("DockAir: cannot persist recovered run: \(error)\n".utf8))
                }
                observe(record, process: process, console: restored, runID: runID, started: started)
                if !sameRun {
                    var labels = record.eventAttributes
                    labels["io.dockair.observation"] = "reconciled"
                    emit("container", "start", record.id, labels: labels)
                }
            } catch {
                // The process may have exited between listing and reconnecting.
                // Retry live runs next pass; missed exit codes stay unknown.
                continue
            }
        }
        await removeExitedContainers(native)
        // Before supervision or service DNS can start a guest on another network.
        await refreshDefaultAnchor(native)
        await supervise(native)
        await refreshServiceDNS()
    }

    func observe(
        _ record: ContainerRecord, process: any RuntimeProcess, console: ConsoleSession,
        runID: String, started: String?
    ) {
        startHealth(record, runID: runID, started: started)
        observedExits.started(container: record.id, runID: runID)
        monitors[record.id]?.cancel()
        monitorRunIDs[record.id] = runID
        monitorStarts[record.id] = started
        monitors[record.id] = Task { [weak self] in
            do {
                let code = try await process.wait()
                try Task.checkCancellation()
                await self?.completeObservation(record, runID: runID, started: started, code: code)
            } catch {
                guard !Task.isCancelled else { return }
                await self?.observationFailed(record.id, runID: runID, error: error)
            }
        }
    }

    private func completeObservation(_ record: ContainerRecord, runID: String, started: String?, code: Int32) async {
        await mutations.acquire()
        defer { mutations.release() }
        guard !closing, monitorRunIDs[record.id] == runID else { return }
        // Do not let a delayed completion overwrite a later native run.
        if let started {
            do {
                let current = try await runtime.container(record.runtimeName)
                guard current["status"]["startedDate"].optionalString == started,
                    current["configuration"]["labels"]["io.dockair.id"].string == record.id
                else {
                    await observationFailed(
                        record.id, runID: runID, error: conflict("native run changed before exit was recorded"))
                    return
                }
            } catch {
                // A deleted runtime cannot confirm which run produced this reply.
                await observationFailed(record.id, runID: runID, error: error)
                return
            }
        }
        guard !closing, monitorRunIDs[record.id] == runID else { return }
        if let console = consoles[record.id] { await console.finish() }
        recordExit(record.id, runID: runID, started: started, code: code)
    }

    private func observationFailed(_ id: String, runID: String, error: any Error) async {
        guard !closing, monitorRunIDs[id] == runID else { return }
        healthTasks.removeValue(forKey: id)?.cancel()
        monitors.removeValue(forKey: id)
        monitorRunIDs.removeValue(forKey: id)
        monitorStarts.removeValue(forKey: id)
        observedExits.fail(runID, message: "Exit observation was interrupted: \(error)")
        // Keep a surviving TTY's FIFO available for the next reconciliation pass.
        if let console = consoles.removeValue(forKey: id) {
            await console.finish(error: error, preservingTerminal: true)
        }
    }
}
