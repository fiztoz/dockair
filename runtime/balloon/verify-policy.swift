@main
enum VerifyIdleBalloonPolicy {
    static func main() {
        let mib = IdleBalloonPolicy.mib
        let limit = 256 * mib
        let full = limit + 128 * mib
        let start = ContinuousClock.now
        var policy = IdleBalloonPolicy()
        func sample(
            cpu: UInt64 = 20, memory: UInt64 = 8, total: UInt64 = 350, available: UInt64 = 150,
            stalls: UInt64 = 0, pressure: Bool = false, balloon: UInt64 = 0
        ) -> IdleBalloonSample {
            let guest = GuestMemoryReading(line: "DA2 \(total * 1024) \(available * 1024) \(stalls) \(balloon * 1024)")!
            return .init(cpuUsec: cpu, memoryBytes: memory * mib, memoryLimit: limit, pressure: pressure, guest: guest)
        }
        func target(_ seconds: Int, _ observation: IdleBalloonSample?) -> UInt64 {
            policy.target(full: full, workloadLimit: limit, sample: observation, now: start + .seconds(seconds))
        }
        precondition(target(0, sample()) == full)
        precondition(target(29, sample()) == full)
        precondition(target(30, sample()) == full - 32 * mib)
        precondition(target(34, sample()) == full - 32 * mib)
        precondition(target(35, sample()) == full - 64 * mib)
        // Unacknowledged requests saturate at reported spare memory minus reserve.
        precondition(target(40, sample()) == full - 86 * mib)
        precondition(target(45, sample()) == full - 86 * mib)
        // Linux MemTotal can stay fixed even after a balloon inflates. Acknowledge measured balloon pages.
        precondition(target(50, sample(available: 100, balloon: 86)) == full - 118 * mib)
        precondition(target(51, sample(cpu: 21)) == full)
        precondition(target(81, sample(cpu: 21)) == full - 32 * mib)
        precondition(target(82, nil) == full)
        precondition(target(83, sample(pressure: true)) == full)
        precondition(target(84, sample(memory: 28)) == full)
        precondition(target(85, sample(available: 50)) == full)
        precondition(target(86, sample(stalls: 1)) == full)
        policy = IdleBalloonPolicy(steadyHeadroom: true)
        precondition(target(90, sample()) == full)
        precondition(target(120, sample()) == full - 22 * mib)
        // Below the idle headroom we hold rather than repeatedly restoring. Activity still restores in one sample.
        precondition(target(125, sample(available: 126, balloon: 22)) == full - 22 * mib)
        precondition(target(126, sample(cpu: 21, available: 120, balloon: 22)) == full)
        precondition(GuestMemoryReading(line: "DA2 8 9 0 0") == nil)
        precondition(GuestMemoryReading(line: "DA2 18446744073709551615 1 0 0") == nil)
        print(
            "Idle dwell, staged requests, pending reclaim, reserve, activity, telemetry loss and guest pressure passed."
        )
    }
}
