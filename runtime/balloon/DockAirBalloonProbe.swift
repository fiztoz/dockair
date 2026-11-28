import Containerization
import Darwin
import Foundation
import Logging
import Synchronization

public enum DockAirBalloonProbe {
    struct Failed: Error { let reason: String }

    private final class CapturedOutput: Writer {
        let bytes = Mutex(Data())
        func write(_ data: Data) throws { bytes.withLock { $0.append(data) } }
        func close() throws {}
    }

    public static func run(
        kernel: String, initLayer: String, rootLayer: String, directory: String,
        balloon: Bool, compact: Bool, steadyHeadroom: Bool, idleDurations: [Int], prewarm: Bool,
        startupDetail: Bool, initReadaheadKib: Int?
    ) async throws {
        let root = URL(fileURLWithPath: directory)
        let initDisk = root.appendingPathComponent("init.ext4")
        let workloadDisk = root.appendingPathComponent("workload.ext4")
        let mib = IdleBalloonPolicy.mib
        let unpacker = EXT4Unpacker(capacityInBytes: 512 * mib)
        try await unpacker.unpack(archive: URL(fileURLWithPath: initLayer), compression: .gzip, at: initDisk)
        try await unpacker.unpack(archive: URL(fileURLWithPath: rootLayer), compression: .gzip, at: workloadDisk)
        let log = Logger(label: "org.dockair.balloon.probe")
        var selectedKernel = Kernel(path: URL(fileURLWithPath: kernel), platform: .linuxArm)
        if let initReadaheadKib { selectedKernel.commandLine.kernelArgs.append("DOCKAIR_DIAGNOSTIC_INIT_READAHEAD_KIB=\(initReadaheadKib)") }
        let base = VZVirtualMachineManager(
            kernel: selectedKernel,
            initialFilesystem: .block(format: "ext4", source: initDisk.path, destination: "/", options: ["ro"]),
            logger: log)
        let id = "balloon-" + UUID().uuidString.lowercased()
        let repeated = idleDurations.count > 1
        let limit = 256 * mib
        let full = limit + VMResources.guestMemoryOverhead
        let target = Mutex<UInt64>(full)
        let telemetry = Mutex<IdleBalloonSample?>(nil)
        let compactions = Mutex<Int>(0)
        let adaptive = DockAirBalloonManager(
            base: base, workloadID: id, workloadLimit: limit, log: log,
            compactBeforeInflation: compact, steadyHeadroom: steadyHeadroom,
            onTarget: { bytes in target.withLock { $0 = bytes } },
            onSample: { sample in telemetry.withLock { $0 = sample } },
            onCompaction: { compactions.withLock { $0 += 1 } })
        let manager: any VirtualMachineManager = balloon ? adaptive : base
        let container = try LinuxContainer(
            id, rootfs: .block(format: "ext4", source: workloadDisk.path, destination: "/"),
            vmm: manager, vm: VMResources(cpus: 1, memoryInBytes: full), logger: log
        ) { config in
            config.memoryInBytes = limit
            config.process.arguments = ["/bin/sleep", String(max(600, idleDurations.reduce(0, +) + 60 * idleDurations.count + 120))]
            config.bootLog = .file(path: root.appendingPathComponent("boot.log"))
        }
        func burst(_ name: String) async throws -> UInt64 {
            let process = try await container.exec(name) { configuration in
                let verify = repeated
                    ? #"for(i=1;i<=96;i++) if(a[i] != (i b)) exit 1"#
                    : #"exit(length(a[96]) != 1048578)"#
                configuration.arguments = [
                    "/usr/bin/awk",
                    #"BEGIN {b="x"; for(i=0;i<20;i++) b=b b; for(i=1;i<=96;i++) a[i]=i b; system("sleep 4"); "# + verify + "}",
                ]
            }
            try await process.start()
            let result = try await process.wait(timeoutInSeconds: 20)
            let observedExit = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            try await process.delete()
            guard result.exitCode == 0 else { throw Failed(reason: "\(name) exited \(result.exitCode)") }
            return observedExit
        }
        func emit(_ value: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: value)
            data.append(10)
            try FileHandle.standardOutput.write(contentsOf: data)
        }
        func observe(_ phase: String, through duration: Int, cycle: Int? = nil, released: UInt64? = nil) async throws -> UInt64 {
            var lowest = full
            for second in 0...duration {
                if let released {
                    let next = released + UInt64(second) * 1_000_000_000
                    let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                    if next > now { try await Task.sleep(nanoseconds: next - now) }
                }
                let current = target.withLock { $0 }
                lowest = min(lowest, current)
                var report: [String: Any] = ["phase": phase, "second": second, "requestedBytes": current]
                if let cycle, let released {
                    report["cycle"] = cycle
                    report["releaseUptimeNs"] = released
                    report["sampleUptimeNs"] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                }
                if let sample = telemetry.withLock({ $0 }) {
                    report["guestCompactions"] = compactions.withLock { $0 }
                    report["guestTotalBytes"] = sample.guest.totalBytes
                    report["guestAvailableBytes"] = sample.guest.availableBytes
                    report["guestBalloonBytes"] = sample.guest.balloonBytes
                    report["guestReclaimEvents"] = sample.guest.pressureCount
                    report["workloadUsageBytes"] = sample.memoryBytes
                    report["workloadCPUUsec"] = sample.cpuUsec
                }
                try emit(report)
                if released == nil && second < duration { try await Task.sleep(for: .seconds(1)) }
            }
            return lowest
        }
        do {
            try await container.create()
            if startupDetail {
                for phase in ["created", "started", "cache-dropped"] {
                    if phase == "started" { try await container.start() }
                    if phase == "cache-dropped" {
                        try await container.withVirtualMachineInstance { vm in
                            guard let vz = vm as? VZVirtualMachineInstance else {
                                throw Failed(reason: "diagnostic cache drop requires this benchmark's private VZ guest")
                            }
                            let agent = try await vz.dialAgent()
                            do {
                                try await agent.sync()
                                try await agent.sysctl(settings: ["vm.drop_caches": "3"])
                            } catch {
                                try? await agent.close()
                                throw error
                            }
                            try await agent.close()
                        }
                    }
                    for second in 0..<10 {
                        let snapshot = try await container.withVirtualMachineInstance { vm in
                            let socket = try await vm.dial(4042)
                            defer { try? socket.close() }
                            return try Self.startupReading(socket)
                        }
                        guard let reading = try JSONSerialization.jsonObject(with: snapshot) as? [String: Any],
                            reading["error"] == nil, reading["meminfoKiB"] != nil,
                            (reading["guestBalloonKiB"] as? NSNumber)?.int64Value == 0,
                            target.withLock({ $0 }) == full
                        else { throw Failed(reason: "missing diagnostic memory counters or balloon inflated during cold startup") }
                        try emit(["phase": phase, "second": second, "guest": reading, "requestedBytes": full])
                        if second < 9 { try await Task.sleep(for: .seconds(1)) }
                    }
                }
                try await container.stop()
                return
            }
            try await container.start()
            if prewarm { _ = try await observe("cold", through: 11) }
            var released = try await burst("warm")
            let before = try await container.statistics(categories: .memoryEvents)
            guard let original = before.memoryEvents else { throw Failed(reason: "no cgroup OOM counters") }
            for (index, duration) in idleDurations.enumerated() {
                let cycle = index + 1
                let minimum = try await observe(
                    "idle", through: duration, cycle: repeated ? cycle : nil, released: repeated ? released : nil)
                var entry: [String: Any] = ["phase": "burst", "minimumTargetBytes": minimum]
                if repeated {
                    // The host must finish measuring the final idle sample before recovery can start.
                    try Self.awaitSampler(cycle: cycle)
                    entry["cycle"] = cycle
                    entry["burstStartUptimeNs"] = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                }
                try emit(entry)
                released = try await burst(repeated ? "recovery-\(cycle)" : "recovery")
                let after = try await container.statistics(categories: .memoryEvents)
                guard let events = after.memoryEvents, original.oom == 0, original.oomKill == 0,
                    events.oom == 0, events.oomKill == 0
                else { throw Failed(reason: "missing or nonzero OOM counters") }
                // Keep the next idle clock anchored at process exit, even if the verification call takes time.
                // A missing or late zero-balloon reading disqualifies this cycle in the host evidence validator.
                var recovery: [String: Any] = ["phase": "recovered", "oom": events.oom, "oomKill": events.oomKill]
                if repeated {
                    let deadline = ContinuousClock.now + .seconds(5)
                    while ContinuousClock.now < deadline,
                        target.withLock({ $0 }) != full || telemetry.withLock({ $0?.guest.balloonBytes }) != 0
                    {
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    recovery["cycle"] = cycle
                    recovery["verifiedAllocationBytes"] = 96 * mib
                    recovery["releaseUptimeNs"] = released
                    if let actual = telemetry.withLock({ $0?.guest.balloonBytes }) {
                        recovery["guestBalloonBytes"] = actual
                    }
                }
                let final = target.withLock { $0 }
                recovery["targetBytes"] = final
                try emit(recovery)
                guard repeated || !balloon || (minimum < full && final == full) else {
                    throw Failed(reason: "no confirmed shrink and restore")
                }
            }
            guard !compact || compactions.withLock({ $0 }) > 0 else {
                throw Failed(reason: "guest compaction was requested but never completed")
            }
            if balloon {
                // Probe after recovery so the shell and sysfs reads cannot perturb the idle samples.
                let captured = CapturedOutput()
                let examine = try await container.exec("balloon-device") { config in
                    config.stdout = captured
                    config.arguments = ["/bin/sh", "-ec", #"""
                        for d in /sys/bus/virtio/devices/virtio*; do
                            [ "$(cat "$d/device")" = 0x0005 ] || continue
                            cat "$d/features"
                            readlink "$d/driver"
                            cat /sys/module/page_reporting/parameters/page_reporting_order 2>/dev/null || echo unavailable
                            exit 0
                        done
                        exit 1
                        """#]
                }
                try await examine.start()
                let status = try await examine.wait(timeoutInSeconds: 10)
                try await examine.delete()
                let lines = captured.bytes.withLock { String(decoding: $0, as: UTF8.self).split(separator: "\n") }
                if status.exitCode == 0 && lines.count == 3 {
                    try emit(["phase": "balloon-device", "features": String(lines[0]), "driver": String(lines[1]),
                              "pageReportingOrder": String(lines[2])])
                } else {
                    try emit(["phase": "balloon-device", "available": false])
                }
            }
            try await container.stop()
        } catch {
            try? await container.stop()
            throw error
        }
    }

    private static func awaitSampler(cycle: Int) throws {
        let expected = Array("sampled \(cycle)\n".utf8)
        let deadline = ContinuousClock.now + .seconds(10)
        var position = 0
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        while position < expected.count, ContinuousClock.now < deadline {
            let ready = poll(&descriptor, 1, 250)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            var byte: UInt8 = 0
            guard ready > 0, read(STDIN_FILENO, &byte, 1) == 1, byte == expected[position] else {
                throw Failed(reason: "Missing host sampler acknowledgement for cycle \(cycle)")
            }
            position += 1
        }
        guard position == expected.count else { throw Failed(reason: "Host sampler timed out in cycle \(cycle)") }
    }

    /// One bounded read-only report from the diagnostic init's port 4042.
    private static func startupReading(_ socket: FileHandle) throws -> Data {
        let deadline = ContinuousClock.now + .seconds(4)
        var descriptor = pollfd(fd: socket.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while ContinuousClock.now < deadline && data.count < 16384 {
            let result = poll(&descriptor, 1, 100)
            if result == 0 || (result < 0 && errno == EINTR) { continue }
            guard result > 0 else { throw Failed(reason: "could not poll diagnostic guest socket") }
            let count = read(descriptor.fd, &chunk, chunk.count)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { break }
            data.append(contentsOf: chunk.prefix(count))
            if data.last == 10 { return data }
        }
        throw Failed(reason: "missing complete startup memory report")
    }
}
