struct GuestMemoryReading: Equatable, Sendable {
    let totalBytes: UInt64
    let availableBytes: UInt64
    let pressureCount: UInt64
    let balloonBytes: UInt64

    init?(line: String) {
        let fields = line.split(separator: " ")
        let maxKiB = UInt64.max / 1024
        guard fields.count == 5, fields[0] == "DA2",
            let total = UInt64(fields[1]), total > 0, total <= maxKiB,
            let available = UInt64(fields[2]), available <= total,
            let pressure = UInt64(fields[3]), let balloon = UInt64(fields[4]), balloon <= maxKiB
        else { return nil }
        totalBytes = total * 1024
        availableBytes = available * 1024
        pressureCount = pressure
        balloonBytes = balloon * 1024
    }
}

struct IdleBalloonSample: Sendable {
    let cpuUsec: UInt64
    let memoryBytes: UInt64
    let memoryLimit: UInt64
    let pressure: Bool
    let guest: GuestMemoryReading
}

struct IdleBalloonPolicy {
    let steadyHeadroom: Bool
    private var previous: IdleBalloonSample?
    private var nextStep: ContinuousClock.Instant?
    private var requested: UInt64?
    static let mib: UInt64 = 1 << 20

    init(steadyHeadroom: Bool = false) {
        self.steadyHeadroom = steadyHeadroom
    }

    mutating func target(
        full: UInt64, workloadLimit: UInt64, sample: IdleBalloonSample?, now: ContinuousClock.Instant
    ) -> UInt64 {
        let previous = self.previous
        self.previous = sample
        // Leave room for kernel activity and new allocations while the host polls.
        let reserve = max(64 * Self.mib, min(256 * Self.mib, workloadLimit / 4))
        guard let sample, sample.guest.totalBytes <= full, sample.guest.balloonBytes <= full,
            sample.guest.availableBytes >= reserve, !sample.pressure, workloadLimit > 0,
            workloadLimit <= full, sample.memoryLimit == workloadLimit, let previous,
            sample.cpuUsec == previous.cpuUsec, sample.memoryBytes <= previous.memoryBytes,
            sample.guest.pressureCount == previous.guest.pressureCount
        else {
            requested = full
            nextStep = now + .seconds(30)
            return full
        }

        let current = requested ?? full
        guard let nextStep, now >= nextStep else { return current }
        self.nextStep = now + .seconds(5)

        // VZ processes requests asynchronously. Subtract bytes requested but not yet
        // released, so two samples of the same free pages cannot fund two steps.
        let observedReturn = sample.guest.balloonBytes
        let requestedReturn = full - current
        let outstanding = requestedReturn > observedReturn ? requestedReturn - observedReturn : 0
        // Keep the inflation ceiling separate from the emergency restore threshold. On the
        // 256 MiB workload direct reclaim started with ~124 MiB available; repeatedly crossing
        // that level destroyed the idle plateau even when the workload remained asleep.
        let idleHeadroom = steadyHeadroom ? max(reserve, min(256 * Self.mib, workloadLimit / 2)) : reserve
        guard sample.guest.availableBytes > idleHeadroom else { return current }
        let spare = sample.guest.availableBytes - idleHeadroom
        guard spare > outstanding else { return current }
        let step = min(32 * Self.mib, spare - outstanding, current - min(current, reserve))
        let aligned = step / Self.mib * Self.mib
        requested = current - aligned
        return current - aligned
    }
}
