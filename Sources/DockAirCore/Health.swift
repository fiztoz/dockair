import Foundation
import Synchronization

func validateHealthcheck(_ health: JSON) throws {
    try checkFields(health, allowed: ["Test", "Interval", "Timeout", "StartPeriod", "StartInterval", "Retries"])
    try validateTypes(
        health, ints: ["Interval", "Timeout", "StartPeriod", "StartInterval", "Retries"], stringArrays: ["Test"])
    let test = health["Test"].strings
    if !test.isEmpty {
        switch test[0] {
        case "NONE": guard test.count == 1 else { throw invalid("NONE health check takes no arguments") }
        case "CMD": guard test.count >= 2, !test[1].isEmpty else { throw invalid("health check requires a command") }
        case "CMD-SHELL":
            guard test.count == 2, !test[1].isEmpty else { throw invalid("CMD-SHELL requires one command string") }
        default: throw invalid("health check Test must begin with CMD, CMD-SHELL or NONE")
        }
        guard test.allSatisfy({ !$0.contains("\0") }) else { throw invalid("health check cannot contain NUL") }
    }
    for key in ["Interval", "Timeout", "StartPeriod", "StartInterval"] {
        let value = health[key].int
        guard value == 0 || value >= 1_000_000 else {
            throw invalid("Healthcheck.\(key) must be zero or at least 1ms in nanoseconds")
        }
    }
    guard (0...Int64(Int32.max)).contains(health["Retries"].int) else {
        throw invalid("health check retries out of range")
    }
}

func mergeHealthcheck(_ config: inout JSON, image: JSON) throws {
    var health = config["Healthcheck"]
    let inherited = image["Healthcheck"]
    if health == .null {
        health = inherited
    } else if inherited != .null {
        for key in ["Test", "Interval", "Timeout", "StartPeriod", "StartInterval", "Retries"] where health[key].isEmpty
        {
            health[key] = inherited[key]
        }
    }
    try validateHealthcheck(health)
    config["Healthcheck"] = health
    // Docker's SHELL is image metadata, never a host shell invocation.
    if !image["Shell"].isEmpty {
        try validateTypes(image, stringArrays: ["Shell"])
        guard image["Shell"].strings.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }) else {
            throw invalid("invalid image shell")
        }
        config["Shell"] = image["Shell"]
    }
}

struct HealthOptions: Sendable {
    let command: [String]
    let interval: Int64
    let timeout: Int64
    let startPeriod: Int64
    let startInterval: Int64
    let retries: Int64

    init?(_ config: JSON) {
        let health = config["Healthcheck"]
        let test = health["Test"].strings
        guard test.count >= 2, ["CMD", "CMD-SHELL"].contains(test[0]) else { return nil }
        command =
            test[0] == "CMD"
            ? Array(test.dropFirst())
            : (config["Shell"].isEmpty ? ["/bin/sh", "-c"] : config["Shell"].strings) + test.dropFirst()
        interval = health["Interval"].int > 0 ? health["Interval"].int : 30_000_000_000
        timeout = health["Timeout"].int > 0 ? health["Timeout"].int : 30_000_000_000
        startPeriod = health["StartPeriod"].int
        startInterval = health["StartInterval"].int > 0 ? health["StartInterval"].int : 5_000_000_000
        retries = health["Retries"].int > 0 ? health["Retries"].int : 3
    }
}

struct HealthState: Sendable {
    let runID: String
    let started: Date
    var status = "starting"
    var failures: Int64 = 0
    var log: [JSON] = []

    var json: JSON { ["Status": .string(status), "FailingStreak": .integer(failures), "Log": .array(log)] }

    mutating func record(_ result: JSON, options: HealthOptions, probeStarted: Date) {
        log.append(result)
        log = Array(log.suffix(5))
        if result["ExitCode"].int == 0 {
            status = "healthy"
            failures = 0
        } else if options.startPeriod == 0 || status != "starting"
            || probeStarted.timeIntervalSince(started) >= Double(options.startPeriod) / 1e9
        {
            failures = min(failures + 1, Int64(Int32.max))
            if failures >= options.retries { status = "unhealthy" }
        }
    }
}

private final class HealthOutput: Sendable {
    private let bytes = Mutex(Data())
    func append(_ chunk: Data) { bytes.withLock { $0.append(chunk.prefix(max(0, 4096 - $0.count))) } }
    var text: String { bytes.withLock { String(decoding: $0, as: UTF8.self) } }
}

private enum HealthProbeEvent: Sendable {
    case started(ContinuousClock.Instant)
    case completed(Int32)
    case startupTimeout
    case timeout
}

/// Budget exec startup separately from the command, as Docker does. Cancellation
/// kills only the exec probe; await its cleanup before starting another.
func runHealthProbe(
    runtime: any ContainerRuntime, name: String, options: HealthOptions, startTimeout: Duration = .seconds(30),
    pod: PodExecProcess? = nil
) async throws -> JSON {
    let start = Date()
    let output = HealthOutput()
    var code: Int32 = -1
    var message = ""
    do {
        let (starts, continuation) = AsyncStream<ContinuousClock.Instant>.makeStream(
            bufferingPolicy: .bufferingOldest(1))
        defer { continuation.finish() }
        code = try await withThrowingTaskGroup(of: HealthProbeEvent.self, returning: Int32.self) { group in
            group.addTask {
                let request: JSON = ["Cmd": .strings(options.command), "AttachStdout": true, "AttachStderr": true]
                let started: @Sendable (any RuntimeProcess) async -> Void = { _ in
                    continuation.yield(ContinuousClock.now)
                }
                let receive: @Sendable (UInt8, Data) async throws -> Void = { _, bytes in output.append(bytes) }
                if let pod {
                    return .completed(
                        try await pod.execute(request: request, stdin: nil, started: started, output: receive))
                }
                let result = try await runtime.execute(
                    name, request: request, stdin: nil, started: started, output: receive)
                return .completed(result)
            }
            group.addTask {
                guard let instant = await starts.first(where: { _ in true }) else { throw CancellationError() }
                return .started(instant)
            }
            group.addTask {
                try await Task.sleep(for: startTimeout)
                return .startupTimeout
            }
            defer { group.cancelAll() }
            var running = false
            while let event = try await group.next() {
                switch event {
                case .started(let instant):
                    running = true
                    group.addTask {
                        try await Task.sleep(
                            until: instant.advanced(by: .nanoseconds(options.timeout)), clock: .continuous)
                        return .timeout
                    }
                case .completed(let result): return result
                case .startupTimeout:
                    if !running {
                        message = "Health check timed out starting exec. "
                        return -1
                    }
                case .timeout:
                    message = "Health check exceeded timeout. "
                    return -1
                }
            }
            throw CancellationError()
        }
    } catch {
        try Task.checkCancellation()
        message = "Health check failed: \(error). "
    }
    try Task.checkCancellation()
    var diagnostic = Data((message + output.text).utf8.prefix(4096))
    // Avoid expanding a partial UTF-8 scalar into a replacement character past
    // the byte limit. The source String is valid UTF-8, so only its tail can split.
    while String(data: diagnostic, encoding: .utf8) == nil { diagnostic.removeLast() }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return [
        "Start": .string(formatter.string(from: start)), "End": .string(formatter.string(from: Date())),
        "ExitCode": .integer(Int64(code)), "Output": .string(String(decoding: diagnostic, as: UTF8.self)),
    ]

}

extension Gateway {
    func startHealth(_ record: ContainerRecord, runID: String, started: String?, pod: PodGatewayMember? = nil) {
        healthTasks.removeValue(forKey: record.id)?.cancel()
        guard let options = HealthOptions(record.config) else {
            healthStates.removeValue(forKey: record.id)
            return
        }
        if healthStates[record.id]?.runID != runID {
            healthStates[record.id] = HealthState(runID: runID, started: parsedDate(started ?? "") ?? Date())
        }
        let runtime = runtime
        let directory = store.directory
        healthTasks[record.id] = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.healthDelay(record.id, runID: runID, options: options) else { return }
                do {
                    try await Task.sleep(for: .nanoseconds(delay))
                    var probe: PodExecProcess?
                    if let pod {
                        guard let helper = try await self?.podHelperPath() else { return }
                        probe = PodExecProcess(
                            helper: helper, stateDirectory: directory + "/pods/" + pod.project,
                            generation: pod.generation, service: pod.service, execID: newID(), expectedRunID: runID)
                    }
                    let result = try await runHealthProbe(
                        runtime: runtime, name: record.runtimeName, options: options, pod: probe)
                    await self?.recordHealth(
                        record, runID: runID, started: started, result: result, options: options, pod: pod)
                } catch { return }
            }
        }
    }

    private func healthDelay(_ id: String, runID: String, options: HealthOptions) -> Int64? {
        guard !closing, let state = healthStates[id], state.runID == runID else { return nil }
        return options.startPeriod > 0 && state.status == "starting"
            && Date().timeIntervalSince(state.started) < Double(options.startPeriod) / 1e9
            ? options.startInterval : options.interval
    }

    func recordHealth(
        _ record: ContainerRecord, runID: String, started: String?, result: JSON, options: HealthOptions,
        pod: PodGatewayMember? = nil
    )
        async
    {
        await mutations.acquire()
        defer { mutations.release() }
        guard !closing, !Task.isCancelled else { return }
        let current: ContainerRecord?
        if let pod {
            guard let live = try? await podMember(record.id), live.generation == pod.generation,
                live.state == "running", live.row["runID"].string == runID
            else { return }
            current = live.record
        } else {
            guard monitorRunIDs[record.id] == runID,
                let native = try? await runtime.container(record.runtimeName),
                native["configuration"]["labels"]["io.dockair.id"].string == record.id,
                native["status"]["startedDate"].optionalString == started, containerState(native) == "running"
            else { return }
            current = store.snapshot().containers[record.id]
        }
        guard !closing, !Task.isCancelled, var health = healthStates[record.id], health.runID == runID else { return }
        let old = health.status
        health.record(result, options: options, probeStarted: parsedDate(result["Start"].string) ?? Date())
        healthStates[record.id] = health
        // The monitor's launch record can predate a rename. Snapshot event
        // attributes at the transition, not when the monitor started.
        if old != health.status, let current {
            var labels = current.config["Labels"]
            labels["name"] = .string(current.name)
            labels["image"] = current.config["Image"]
            emit("container", "health_status: " + health.status, record.id, labels: labels)
        }
    }

    func observePodHealth(_ members: [String: PodGatewayMember]) {
        guard let enginePodProject, !closing else { return }
        let receipts = store.snapshot().enginePodContainers
        for id in podHealthIDs {
            if receipts[id] == nil || receipts[id]?["removed"] == true {
                healthTasks.removeValue(forKey: id)?.cancel()
                healthStates.removeValue(forKey: id)
                podHealthIDs.remove(id)
            } else if members[id]?.state != "running" {
                healthTasks.removeValue(forKey: id)?.cancel()
            }
        }
        for member in members.values where member.project == enginePodProject && member.state == "running" {
            guard let receipt = receipts[member.id], !receipt["removed"].bool, member.row["engineManaged"].bool,
                let runID = member.row["runID"].optionalString,
                HealthOptions(member.config) != nil,
                healthTasks[member.id] == nil || healthStates[member.id]?.runID != runID
            else { continue }
            podHealthIDs.insert(member.id)
            startHealth(member.record, runID: runID, started: member.row["startedAt"].optionalString, pod: member)
        }
    }
}
