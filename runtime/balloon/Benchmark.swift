import ArgumentParser
import ContainerRuntimeLinuxServer

extension RuntimeLinuxHelper {
    struct Benchmark: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Run an isolated VM memory benchmark.")
        @Argument var kernel: String
        @Argument var initLayer: String
        @Argument var rootLayer: String
        @Argument var directory: String
        @Flag var balloon = false
        @Flag(help: "Compact guest memory before the first inflation of each idle interval.") var compact = false
        @Flag(help: "Reserve extra idle headroom before further inflation.") var steadyHeadroom = false
        @Flag(help: "Measure twelve cold samples before warming this same guest.") var prewarm = false
        @Option(help: "Seconds to observe idle, including a sample at second zero.") var idleSeconds = 100
        @Option(help: "Comma-separated idle durations for successive recovery cycles on one VM.") var cycleIdleSeconds: String?
        @Flag(help: "Profile startup and guest page-cache reclamation in the private diagnostic image.") var startupDetail = false
        @Option(help: "Diagnostic private init disk read ahead in KiB (16 only).") var initReadaheadKib: Int?

        func run() async throws {
            guard (100...1800).contains(idleSeconds) else { throw ValidationError("idle-seconds must be 100 to 1800") }
            var durations = [idleSeconds]
            if let cycleIdleSeconds {
                let fields = cycleIdleSeconds.split(separator: ",", omittingEmptySubsequences: false)
                durations = fields.compactMap { Int($0) }
                guard balloon, prewarm, !startupDetail, idleSeconds == 100, (2...12).contains(fields.count),
                    durations.count == fields.count, durations.allSatisfy({ (100...1800).contains($0) })
                else { throw ValidationError("cycle-idle-seconds requires --balloon --prewarm and 2–12 durations of 100–1800 s") }
            }
            guard balloon || (!compact && !steadyHeadroom) else {
                throw ValidationError("select --balloon for an adaptive policy")
            }
            guard initReadaheadKib == nil || (balloon && (startupDetail || prewarm) && initReadaheadKib == 16) else {
                throw ValidationError("--init-readahead-kib 16 requires --balloon and a startup-detail or prewarm benchmark")
            }
            guard !startupDetail || (balloon && !prewarm && !compact && !steadyHeadroom) else {
                throw ValidationError("--startup-detail requires --balloon and runs its own cold stages")
            }
            try await DockAirBalloonProbe.run(
                kernel: kernel, initLayer: initLayer, rootLayer: rootLayer,
                directory: directory, balloon: balloon, compact: compact, steadyHeadroom: steadyHeadroom,
                idleDurations: durations, prewarm: prewarm, startupDetail: startupDetail, initReadaheadKib: initReadaheadKib)
        }
    }
}
