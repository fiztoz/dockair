import ArgumentParser
import Darwin
import DockAirCore
import Foundation

@main struct DockAir: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "dockair", abstract: "Docker Engine gateway for Apple Container, written in Swift.",
        version: dockAirVersion,
        subcommands: [
            GuestWatch.self, Start.self, Serve.self, Stop.self, Status.self, Resources.self, Environment.self,
            Doctor.self, Build.self,
            Sandbox.self, BuildKit.self, Compose.self, KubernetesCommand.self,
            HostDNS.self, UserSocket.self, SystemSocket.self, Version.self,
            CollectLogs.self, PodSeedVolume.self, PodUnpackImage.self,
        ]
    )
}

struct CollectLogs: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "_collect-logs", shouldDisplay: false)
    func run() throws {
        do { try collectWorkloadLogs() } catch { throw ExitCode.failure }
    }
}

struct PodSeedVolume: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "pod-seed-volume", shouldDisplay: false)
    @Option var rootfs: String
    @Option var destination: String
    @Option var output: String
    @Option var sizeMib: UInt64

    func run() throws {
        try seedPodVolume(rootfs: rootfs, destination: destination, output: output, sizeMiB: sizeMib)
    }
}

struct PodUnpackImage: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "pod-unpack-image", shouldDisplay: false)
    @Option var store: String
    @Option var reference: String
    @Option var rootDigest: String
    @Option var manifestDigest: String

    func run() async throws {
        try await unpackPodImage(
            store: store, reference: reference, rootDigest: rootDigest, manifestDigest: manifestDigest)
    }
}

typealias CommonOptions = ScopedCommonOptions<DockAir>

func dockAirDirectory(_ dataDir: String?) -> String {
    URL(
        fileURLWithPath: dataDir ?? ProcessInfo.processInfo.environment["DOCKAIR_HOME"] ?? FileManager.default
            .homeDirectoryForCurrentUser.path + "/.dockair"
    ).standardizedFileURL.path
}

struct ScopedCommonOptions<Command>: ParsableArguments {
    @Option(name: .long, help: "State directory. Defaults to DOCKAIR_HOME or ~/.dockair.")
    var dataDir: String?
    @Option(name: .long, help: "Unix socket. Defaults to DOCKAIR_SOCKET or DATA_DIR/docker.sock.")
    var socket: String?
    @Option(name: .long, help: "Apple Container executable used for builds.")
    var containerBin: String?
    var directory: String { dockAirDirectory(dataDir) }
    var socketPath: String {
        URL(
            fileURLWithPath: socket ?? ProcessInfo.processInfo.environment["DOCKAIR_SOCKET"] ?? directory
                + "/docker.sock"
        ).standardizedFileURL.path
    }
    var binary: String { containerBin ?? ProcessInfo.processInfo.environment["DOCKAIR_CONTAINER"] ?? "container" }
}

struct Serve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Run the gateway in the foreground.")
    @OptionGroup var options: CommonOptions
    @OptionGroup var dns: GatewayDNSOptions
    @Flag(help: "Wait for Apple Container after an interrupted startup connection. Does not start the service.")
    var waitForRuntime = false
    @Flag(help: .hidden) var daemonized = false
    mutating func run() async throws {
        if daemonized { _ = setsid() }
        signal(SIGPIPE, SIG_IGN)
        let config = try dns.settings()
        let enginePodProject = ProcessInfo.processInfo.environment["DOCKAIR_ENGINE_POD_PROJECT"]
        if let enginePodProject { try ComposePodPlan.validateProjectName(enginePodProject) }
        let runtime = try await NativeRuntime(waitForRuntime: waitForRuntime)
        let store = try Store(directory: options.directory)
        let gateway = Gateway(
            store: store, runtime: runtime, containerBinary: options.binary,
            bridgePolicy: .cli(override: ProcessInfo.processInfo.environment["DOCKAIR_DEFAULT_NETWORK_ANCHOR"]),
            logCollector: try URL(fileURLWithPath: executablePath(CommandLine.arguments[0])).resolvingSymlinksInPath()
                .path, enginePodProject: enginePodProject)
        let server = try await GatewayServer.start(
            gateway: gateway, socket: options.socketPath, hostDNSDomain: config.domain, hostDNSPort: config.port)
        await gateway.onShutdown { await server.stop() }
        let signals = terminationSignals { Task { await server.stop() } }
        defer { for source in signals { source.cancel() } }
        print("DockAir \(dockAirVersion) ready: \(options.socketPath) (Swift/XPC, Docker API \(dockerAPIVersion))")
        try await server.wait()
        await server.stop()
    }
}
struct Start: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Start the gateway in the background.")
    @OptionGroup var options: CommonOptions
    @OptionGroup var dns: GatewayDNSOptions
    mutating func run() async throws {
        let config = try dns.settings()
        let socket = options.socketPath
        let selectedProject = ProcessInfo.processInfo.environment["DOCKAIR_ENGINE_POD_PROJECT"]
        if let selectedProject { try ComposePodPlan.validateProjectName(selectedProject) }
        func ready() async throws -> Bool {
            guard let response = try await existingGatewayStatus(socket: socket) else { return false }
            guard response.status == 200 else {
                throw ValidationError("the socket did not return a DockAir status; check --socket")
            }
            let status = try JSON.decode(response.body)
            guard status["runtime"] == "ready" else {
                throw ValidationError("the gateway is running but its runtime is unavailable; check dockair status")
            }
            if let domain = config.domain {
                let listener = status["hostDNS"]
                guard listener["domain"].string == domain, config.port == 0 || listener["port"].int == config.port
                else {
                    throw ValidationError(
                        "the running gateway has different host DNS settings; use dockair host-dns serve or restart the gateway with the requested options"
                    )
                }
            }
            if let selectedProject, status["enginePodProject"] != .string(selectedProject) {
                throw ValidationError(
                    "the running gateway uses a different Compose pod project; start a separate gateway or restart with DOCKAIR_ENGINE_POD_PROJECT="
                        + selectedProject)
            }
            return true
        }
        if try await ready() {
            print("DockAir is already running.")
            return
        }
        guard !Store.isHeld(options.directory) else {
            throw ValidationError("the data directory is in use; check the gateway socket or wait for shutdown")
        }
        _ = try await NativeRuntime()
        try privateDirectory(options.directory)
        let logPath = options.directory + "/daemon.log"
        let fd = open(logPath, O_CREAT | O_APPEND | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ValidationError("cannot open daemon log: \(logPath)") }
        let log = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? log.close() }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: try executablePath(CommandLine.arguments[0]))
            .resolvingSymlinksInPath()
        child.arguments = [
            "serve", "--daemonized", "--data-dir", options.directory, "--socket", options.socketPath, "--container-bin",
            options.binary,
        ]
        if let domain = config.domain {
            child.arguments?.append(contentsOf: ["--host-dns-domain", domain, "--host-dns-port", String(config.port)])
        }
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = log
        child.standardError = log
        try child.run()
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            if try await ready() {
                print("DockAir is running.\nexport DOCKER_HOST=\(shellQuote("unix://" + options.socketPath))")
                return
            }
            if !child.isRunning { throw ValidationError("gateway exited; see \(logPath)") }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ValidationError("gateway did not become ready; see \(logPath)")
    }
}
struct Stop: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Stop DockAir; containers continue running.")
    @OptionGroup var options: CommonOptions
    mutating func run() async throws {
        let response = try await requestDaemon(socket: options.socketPath, method: "POST", path: "/dockair/stop")
        guard response.status == 200 else { throw ValidationError(String(decoding: response.body, as: UTF8.self)) }
        // The socket goes first. A request can take longer; a build may need its whole grace.
        let directory = try JSON.decode(response.body)["dataDir"].string
        let started = ContinuousClock.now
        var noticed = false
        while ContinuousClock.now - started < appleBuildGrace + .seconds(10) {
            if !FileManager.default.fileExists(atPath: options.socketPath), !Store.isHeld(directory) {
                print("DockAir stopped. Containers continue running.")
                return
            }
            if !noticed, ContinuousClock.now - started > .seconds(2) {
                noticed = true
                FileHandle.standardError.write(Data("Waiting for running requests to end…\n".utf8))
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ValidationError("shutdown is still in progress; see daemon.log")
    }
}
struct Status: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show gateway and runtime status.")
    @OptionGroup var options: CommonOptions
    mutating func run() async throws {
        let response = try await requestDaemon(socket: options.socketPath)
        let value = try JSON.decode(response.body)
        print(
            "DockAir \(value["version"].string) · Swift/XPC · runtime \(value["runtime"].string)\nSocket: \(options.socketPath)\nData: \(options.directory)"
        )
        let anchor = value["defaultNetworkAnchor"].string
        if !anchor.isEmpty, anchor != "disabled" { print("Default network anchor: \(anchor)") }
        let hostDNS = value["hostDNS"]
        if !hostDNS["domain"].string.isEmpty {
            print("Host DNS: \(hostDNS["domain"].string) on 127.0.0.1:\(hostDNS["port"].int)")
        }
        guard response.status == 200, value["runtime"].string == "ready" else {
            throw ValidationError(value["detail"].string)
        }
    }
}
struct Environment: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "env", abstract: "Print the DOCKER_HOST export.")
    @OptionGroup var options: CommonOptions
    mutating func run() { print("export DOCKER_HOST=\(shellQuote("unix://" + options.socketPath))") }
}
struct Doctor: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Check macOS, runtime and client prerequisites.")
    @OptionGroup var options: CommonOptions
    mutating func run() async throws {
        print(
            "DockAir \(dockAirVersion) (Swift)\nHost: \(ProcessInfo.processInfo.operatingSystemVersionString)\nData: \(options.directory)\nSocket: \(options.socketPath)"
        )
        let runtime = try await NativeRuntime()
        let health = try await runtime.health()
        print("Runtime: ready (\(health["apiServerVersion"].string), direct XPC)")
        print(
            "Gateway: \((try? await requestDaemon(socket: options.socketPath, path: "/_ping").status) == 200 ? "running" : "stopped")"
        )
        print("Build command: \((try? executablePath(options.binary)) ?? "missing")")
        print("Docker CLI: \((try? executablePath("docker")) ?? "missing (optional client)")")
    }
}
struct Build: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Forward arguments to Apple's BuildKit command.")
    @Argument(parsing: .captureForPassthrough) var arguments: [String] = []
    mutating func run() async throws {
        let binary = ProcessInfo.processInfo.environment["DOCKAIR_CONTAINER"] ?? "container"
        let arguments = arguments
        let runner = ProcessRunner(binary: binary, grace: appleBuildGrace)
        let code = try await cancellable {
            try await runner.stream(["build"] + arguments) { stream, data in
                try (stream == 1 ? FileHandle.standardOutput : FileHandle.standardError).write(contentsOf: data)
            }
        }
        if code != 0 { throw ExitCode(code) }
    }
}
struct BuildKit: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "buildkit", abstract: "Serve Apple's running builder over a private Buildx remote socket.")
    @Option(help: "BuildKit Unix socket. Defaults to DOCKAIR_BUILDKIT_SOCKET or DOCKAIR_HOME/buildkit.sock.")
    var socket: String?
    @Option(help: "Name of the running Apple Container worker that hosts buildkitd.")
    var worker = "buildkit"
    mutating func run() async throws {
        signal(SIGPIPE, SIG_IGN)
        let environment = ProcessInfo.processInfo.environment
        let directory =
            environment["DOCKAIR_HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path + "/.dockair"
        let path = URL(
            fileURLWithPath: socket ?? environment["DOCKAIR_BUILDKIT_SOCKET"] ?? directory + "/buildkit.sock"
        ).standardizedFileURL.path
        let runtime = try await NativeRuntime()
        let worker = self.worker
        let server = try await cancellable {
            try await BuildKitServer.start(runtime: runtime, socket: path, worker: worker)
        }
        let signals = terminationSignals { Task { await server.stop() } }
        defer { for source in signals { source.cancel() } }
        print("DockAir BuildKit ready: \(path)")
        print("docker buildx create --name dockair-native --driver remote \(shellQuote("unix://" + path))")
        try await server.wait()
        await server.stop()
    }
}
struct Sandbox: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Run one Python file in a disposable microVM without networking.")
    @OptionGroup var options: CommonOptions
    @Option(help: "Execution timeout, including image preparation (e.g. 10s or 500ms).") var timeout = "10s"
    @Option(help: "OCI image containing python3.") var image = "python:3.12-alpine"
    @Option(help: "Memory limit (e.g. 512M).") var memory = "512M"
    @Option(help: "Whole virtual CPU count.") var cpus = 2
    @Argument(help: "Python source file.") var file: String
    mutating func run() async throws {
        let runtime = try await NativeRuntime()
        let duration = try parseDuration(timeout)
        let bytes = try parseBytes(memory)
        let file = file
        let image = image
        let cpus = cpus
        do {
            let code = try await cancellable {
                try await runtime.sandbox(file: file, image: image, memory: bytes, cpus: cpus, timeout: duration) {
                    stream, data in
                    try (stream == 1 ? FileHandle.standardOutput : FileHandle.standardError).write(contentsOf: data)
                }
            }
            if code != 0 { throw ExitCode(code) }
        } catch is DeadlineExceeded { throw ExitCode(124) } catch is CancellationError { throw ExitCode(130) }
    }
}
struct Version: ParsableCommand {
    mutating func run() { print("DockAir \(dockAirVersion) (Swift, Docker API \(dockerAPIVersion))") }
}

func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'" }
func terminationSignals(
    _ numbers: [Int32] = [SIGINT, SIGTERM], _ action: @escaping @Sendable () -> Void
) -> [any DispatchSourceSignal] {
    numbers.map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler(handler: action)
        source.resume()
        return source
    }
}
func cancellable<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let task = Task { try await operation() }
    let sources = terminationSignals { task.cancel() }
    defer { for source in sources { source.cancel() } }
    return try await task.value
}
func parseDuration(_ input: String) throws -> Duration {
    let suffix = input.hasSuffix("ms") ? "ms" : input.hasSuffix("s") ? "s" : ""
    let raw = suffix.isEmpty ? input : String(input.dropLast(suffix.count))
    guard let value = Double(raw), value.isFinite, value > 0, value <= 86400 else {
        throw ValidationError("timeout must be positive and at most one day")
    }
    return .seconds(value / (suffix == "ms" ? 1000 : 1))
}
func parseBytes(_ input: String) throws -> Int64 {
    let lower = input.lowercased()
    let digits = lower.prefix { $0.isNumber }
    let suffix = String(lower.dropFirst(digits.count))
    let powers = ["": 0, "b": 0, "k": 1, "kb": 1, "kib": 1, "m": 2, "mb": 2, "mib": 2, "g": 3, "gb": 3, "gib": 3]
    guard let number = Int64(digits), let power = powers[suffix], number > 0 else {
        throw ValidationError("memory must be a positive byte count or K/M/G value")
    }
    let (bytes, overflow) = number.multipliedReportingOverflow(by: Int64(pow(1024.0, Double(power))))
    guard !overflow else { throw ValidationError("memory limit is too large") }
    return bytes
}

struct GuestWatch: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "watch",
        abstract: "Mirror a host directory to /.dockair-sync in a guest with the opt-in DockAir init image.")
    @OptionGroup var options: CommonOptions
    @Option(help: "Host directory to mirror.") var source: String
    @Argument(help: "Running DockAir container.") var container: String

    mutating func run() async throws {
        signal(SIGPIPE, SIG_IGN)
        try await watchGuestFiles(socket: options.socketPath, container: container, source: source)
    }
}
