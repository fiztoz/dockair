import Containerization
import ContainerizationExtras
import Darwin
import Foundation
import Logging
import Synchronization
@preconcurrency import Virtualization

struct DockAirBalloonManager: VirtualMachineManager {
    let base: VZVirtualMachineManager
    let workloadID: String
    let workloadLimit: UInt64
    let log: Logger
    var compactBeforeInflation = false
    var steadyHeadroom = false
    var onTarget: @Sendable (UInt64) -> Void = { _ in }
    var onSample: (@Sendable (IdleBalloonSample?) -> Void)?
    var onCompaction: @Sendable () -> Void = {}

    func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
        var configuration = config.configuration
        configuration.extensions.append(
            DockAirBalloon(
                id: workloadID, limit: workloadLimit, log: log,
                compactBeforeInflation: compactBeforeInflation, steadyHeadroom: steadyHeadroom,
                onTarget: onTarget, onSample: onSample, onCompaction: onCompaction))
        return try base.create(config: StandardVMConfig(configuration: configuration))
    }
}

private final class DockAirBalloon: VZInstanceExtension, Sendable {
    let id: String
    let limit: UInt64
    let log: Logger
    let compactBeforeInflation: Bool
    let steadyHeadroom: Bool
    let onTarget: @Sendable (UInt64) -> Void
    let onSample: (@Sendable (IdleBalloonSample?) -> Void)?
    let onCompaction: @Sendable () -> Void
    private let tasks = Mutex<[Task<Void, Never>]>([])
    private let latest = Mutex<(Instant, IdleBalloonSample)?>(nil)
    private let bootMemory = Mutex<UInt64>(0)
    private typealias Instant = ContinuousClock.Instant

    init(
        id: String, limit: UInt64, log: Logger, compactBeforeInflation: Bool, steadyHeadroom: Bool,
        onTarget: @escaping @Sendable (UInt64) -> Void,
        onSample: (@Sendable (IdleBalloonSample?) -> Void)?, onCompaction: @escaping @Sendable () -> Void
    ) {
        self.id = id
        self.limit = limit
        self.log = log
        self.compactBeforeInflation = compactBeforeInflation
        self.steadyHeadroom = steadyHeadroom
        self.onTarget = onTarget
        self.onSample = onSample
        self.onCompaction = onCompaction
    }

    func configureVZ(
        _ config: inout VZVirtualMachineConfiguration,
        allocator: any AddressAllocator<Character>, storageDeviceCount: Int, mountsByID: [String: [Mount]]
    ) throws {
        let full = config.memorySize
        bootMemory.withLock { $0 = full }
        config.memoryBalloonDevices.append(VZVirtioTraditionalMemoryBalloonDeviceConfiguration())
    }

    func didCreate(_ instance: VZVirtualMachineInstance) throws {
        let full = bootMemory.withLock { $0 }
        onTarget(full)
        log.info("Configured idle memory balloon", metadata: ["vmBytes": "\(full)", "workloadBytes": "\(limit)"])
        let observer = Task { [weak instance] in
            while !Task.isCancelled, instance != nil {
                if let instance, instance.state == .running {
                    // Use request start time, so a stalled RPC cannot renew the idle lease.
                    let started = Instant.now
                    let sample = await self.sample(instance)
                    self.latest.withLock { $0 = sample.map { (started, $0) } }
                    self.onSample?(sample)
                } else {
                    self.latest.withLock { $0 = nil }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        let controller = Task { [weak instance] in
            var policy = IdleBalloonPolicy(steadyHeadroom: self.steadyHeadroom)
            var preparedAt: Instant?
            while !Task.isCancelled, instance != nil {
                if let instance {
                    let now = Instant.now
                    let reading = self.latest.withLock { reading -> (Instant, IdleBalloonSample)? in
                        guard let reading, now - reading.0 < .seconds(3) else { return nil }
                        return reading
                    }
                    let target = policy.target(full: full, workloadLimit: self.limit, sample: reading?.1, now: now)
                    if target == full {
                        preparedAt = nil
                    } else if self.compactBeforeInflation && preparedAt == nil {
                        // No inflation has been requested in this idle interval. Compact once while the VM
                        // has the full allowance, then wait for telemetry sampled after the operation.
                        await self.compact(instance)
                        preparedAt = .now
                    }
                    instance.vmQueue.sync {
                        guard !Task.isCancelled, instance.vzVirtualMachine.state == .running else { return }
                        if let preparedAt, target < full, let reading, reading.0 <= preparedAt { return }
                        self.request(target, on: instance)
                    }
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        tasks.withLock { $0 = [observer, controller] }
    }

    private func compact(_ instance: VZVirtualMachineInstance) async {
        guard let agent = try? await instance.dialAgent() else { return }
        do {
            try await agent.sysctl(settings: ["vm.compact_memory": "1"])
            onCompaction()
        } catch {
            log.debug("Guest memory compaction unavailable", metadata: ["error": "\(error)"])
        }
        try? await agent.close()
    }

    func willStop(_ instance: VZVirtualMachineInstance) async throws {
        tasks.withLock { value in
            for task in value { task.cancel() }
            value.removeAll()
        }
        let full = bootMemory.withLock { $0 }
        instance.vmQueue.sync { request(full, on: instance) }
    }

    private func sample(_ instance: VZVirtualMachineInstance) async -> IdleBalloonSample? {
        guard let agent = try? await instance.dialAgent() else { return nil }
        let stats = try? await agent.containerStatistics(
            containerIDs: [id], categories: [.cpu, .memory, .memoryEvents])
        try? await agent.close()
        guard let stats, stats.count == 1, let row = stats.first, row.id == id,
            let cpu = row.cpu, let memory = row.memory, let events = row.memoryEvents,
            let socket = try? await instance.dial(4041)
        else { return nil }
        defer { try? socket.close() }
        guard let guest = Self.readGuestMemory(socket) else { return nil }
        let pressure =
            memory.swapUsageBytes > 0 || events.low > 0 || events.high > 0 || events.max > 0
            || events.oom > 0 || events.oomKill > 0
        return .init(
            cpuUsec: cpu.usageUsec, memoryBytes: memory.usageBytes, memoryLimit: memory.limitBytes,
            pressure: pressure, guest: guest)
    }

    private static func readGuestMemory(_ socket: FileHandle) -> GuestMemoryReading? {
        let deadline = Instant.now + .seconds(1)
        var descriptor = pollfd(fd: socket.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var data = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 96)
        while Instant.now < deadline, data.count < 96 {
            let ready = poll(&descriptor, 1, 100)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { return nil }
            let count = read(descriptor.fd, &buffer, buffer.count)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { return nil }
            data.append(contentsOf: buffer.prefix(count))
            if data.last == 10 {
                guard data.count <= 96 else { return nil }
                return GuestMemoryReading(line: String(decoding: data.dropLast(), as: UTF8.self))
            }
        }
        return nil
    }

    // Only call on the VZ owning queue. The getter is a requested allowance, not measured residency.
    private func request(_ target: UInt64, on instance: VZVirtualMachineInstance) {
        guard
            let device = instance.vzVirtualMachine.memoryBalloonDevices
                .compactMap({ $0 as? VZVirtioTraditionalMemoryBalloonDevice }).first,
            device.targetVirtualMachineMemorySize != target
        else { return }
        device.targetVirtualMachineMemorySize = target
        onTarget(device.targetVirtualMachineMemorySize)
        log.info("Requested VM balloon target", metadata: ["bytes": "\(device.targetVirtualMachineMemorySize)"])
    }
}
