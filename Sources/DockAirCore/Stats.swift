import Darwin
import Foundation

extension Gateway {
    /// Moby 26 stats semantics over Apple's per-sandbox statistics. Samples are
    /// taken once per second; non-running containers report empty frames.
    func containerStats(_ request: Request, ref: String) async throws -> Response {
        let (record, _) = try await lookup(ref)
        let stream = try statsBool(request, "stream", default: true)
        let oneShot = try statsBool(request, "one-shot", default: false)
        if stream && oneShot { throw invalid("cannot have stream=true and one-shot=true") }
        let runtime = runtime
        let store = store
        let sampler = StatsSampler(record: record)
        guard stream else {
            // Like Moby, an unprimed one-shot sample has empty precpu_stats.
            var frame = try await sampler.next(runtime: runtime, strict: true)
            if !oneShot, frame.running {
                try await Task.sleep(for: .seconds(1))
                frame = try await sampler.next(runtime: runtime, strict: true)
            }
            return try Response(json: frame.json)
        }
        return Response(contentType: "application/json") { output in
            while true {
                try Task.checkCancellation()
                // A removed or renamed-away record ends the stream, as in Moby.
                guard (try? store.container(record.id))?.runtimeName == record.runtimeName else { return }
                try await output.json(try await sampler.next(runtime: runtime, strict: false).json)
                try await Task.sleep(for: .seconds(1))
            }
        }
    }
}

/// Moby's `BoolValueOrDefault`: absent uses the default; these spellings are false.
private func statsBool(_ request: Request, _ key: String, default value: Bool) throws -> Bool {
    guard let values = request.query[key] else { return value }
    guard values.count == 1 else { throw invalid("\(key) accepts one value") }
    return !["", "0", "no", "false", "none"].contains(values[0].trimmingCharacters(in: .whitespaces).lowercased())
}

/// Carries the previous CPU sample so each frame has `precpu_stats`.
private actor StatsSampler {
    let record: ContainerRecord
    var previousCPU: JSON = emptyCPUStats
    var previousRead = zeroStatsTime

    init(record: ContainerRecord) { self.record = record }

    /// Strict sampling surfaces runtime failures; streams degrade to empty frames.
    func next(runtime: any ContainerRuntime, strict: Bool) async throws -> (json: JSON, running: Bool) {
        var native: JSON?
        do { native = try await runtime.container(record.runtimeName) } catch {
            if strict && runtimeError(error).status != 404 { throw error }
        }
        var frame = emptyStats(record)
        var running = false
        if let native, native["status"]["state"].string == "running",
            native["configuration"]["labels"]["io.dockair.id"].string == record.id
        {
            do {
                let sample = try await runtime.stats(record.runtimeName)
                frame = dockerStats(
                    sample, record: record, cpus: max(native["configuration"]["resources"]["cpus"].int, 1),
                    uptime: clock_gettime_nsec_np(CLOCK_UPTIME_RAW), read: Date())
                running = true
            } catch {
                if strict { throw error }
            }
        }
        frame["precpu_stats"] = previousCPU
        frame["preread"] = previousRead
        previousCPU = frame["cpu_stats"]
        previousRead = frame["read"]
        return (frame, running)
    }
}

let zeroStatsTime: JSON = "0001-01-01T00:00:00Z"
let emptyCPUStats: JSON = [
    "cpu_usage": ["total_usage": 0, "usage_in_kernelmode": 0, "usage_in_usermode": 0],
    "throttling_data": ["periods": 0, "throttled_periods": 0, "throttled_time": 0],
]

/// Moby's encoding of `StatsJSON{Name, ID}` for containers that are not running.
func emptyStats(_ record: ContainerRecord) -> JSON {
    [
        "read": zeroStatsTime, "preread": zeroStatsTime, "pids_stats": [:],
        "blkio_stats": ["io_service_bytes_recursive": .null], "num_procs": 0, "storage_stats": [:],
        "cpu_stats": emptyCPUStats, "precpu_stats": emptyCPUStats, "memory_stats": [:],
        "name": .string("/" + record.name), "id": .string(record.id),
    ]
}

/// Maps Apple's `ContainerStats` to Docker's StatsJSON. `system_cpu_usage` is
/// synthetic: monotonic nanoseconds times the guest's vCPUs. Docker's CPU
/// formula then yields guest CPU time over wall time, so 100% is one vCPU.
func dockerStats(_ sample: JSON, record: ContainerRecord, cpus: Int64, uptime: UInt64, read: Date) -> JSON {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    func value(_ key: String) -> JSON { sample[key] == .null ? 0 : sample[key] }
    var cpu = emptyCPUStats
    cpu["cpu_usage"]["total_usage"] = .integer(sample["cpuUsageUsec"].int &* 1000)
    cpu["system_cpu_usage"] = .integer(Int64(clamping: uptime) &* cpus)
    cpu["online_cpus"] = .integer(cpus)
    var frame = emptyStats(record)
    frame["read"] = .string(formatter.string(from: read))
    frame["cpu_stats"] = cpu
    frame["memory_stats"] = ["usage": value("memoryUsageBytes"), "limit": value("memoryLimitBytes"), "stats": [:]]
    frame["pids_stats"] = ["current": value("numProcesses")]
    frame["blkio_stats"] = [
        "io_service_bytes_recursive": [
            ["major": 0, "minor": 0, "op": "read", "value": value("blockReadBytes")],
            ["major": 0, "minor": 0, "op": "write", "value": value("blockWriteBytes")],
        ]
    ]
    if sample["networkRxBytes"] != .null || sample["networkTxBytes"] != .null {
        frame["networks"] = [
            "eth0": [
                "rx_bytes": value("networkRxBytes"), "rx_packets": 0, "rx_errors": 0, "rx_dropped": 0,
                "tx_bytes": value("networkTxBytes"), "tx_packets": 0, "tx_errors": 0, "tx_dropped": 0,
            ]
        ]
    }
    return frame
}
