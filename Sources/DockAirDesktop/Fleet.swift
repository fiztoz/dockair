import DockAirCore
import Foundation
import Observation

struct Machine: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let image: String
    let state: String
    let status: String
    // A Docker rename need not rename the Apple VM. Never guess from the display name.
    func orchardLink(in inventory: [JSON]) throws -> URL {
        let owned = inventory.filter { $0["configuration"]["labels"]["io.dockair.id"].string == id }
        guard owned.count == 1, let native = owned.first?["configuration"]["id"].string,
            native.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9._-]{0,62}/) != nil,
            let link = URL(string: "orchard://container/" + native)
        else { throw APIError(409, "No unique Apple container matches this DockAir ID. Refresh and try again.") }
        return link
    }

    var running: Bool { state == "running" }
    var controllable: Bool { ["running", "exited", "created"].contains(state) }

    static func list(_ data: Data) throws -> [Machine] {
        var ids = Set<String>()
        return try data.split(separator: 10).map { line in
            let row = try JSON.decode(Data(line))
            let id = row["ID"].string
            guard id.wholeMatch(of: /[a-f0-9]{64}/) != nil, ids.insert(id).inserted,
                !row["Names"].string.isEmpty, !row["State"].string.isEmpty
            else { throw APIError(502, "Expected a unique, full DockAir container ID and state.") }
            return Machine(
                id: id, name: row["Names"].string, image: row["Image"].string,
                state: row["State"].string, status: row["Status"].string)
        }
    }
}

struct Sample: Identifiable, Sendable {
    let id = UUID()
    let time = Date()
    let cpu: Double
    let memory: Double

    init(_ data: Data) throws {
        let row = try JSON.decode(data)
        let percent = row["CPUPerc"].string
        let usage = row["MemUsage"].string.prefix { $0 != " " && $0 != "/" }
        let amount = usage.prefix { $0.isNumber || $0 == "." }
        let scale: [String: Double] = ["B": 1 / 1_048_576, "KiB": 1 / 1024, "MiB": 1, "GiB": 1024, "TiB": 1_048_576]
        guard percent.hasSuffix("%"), let cpu = Double(percent.dropLast()), cpu.isFinite, cpu >= 0,
            let value = Double(amount), value >= 0, let multiplier = scale[String(usage.dropFirst(amount.count))],
            (value * multiplier).isFinite
        else { throw APIError(502, "Docker returned an unreadable stats sample.") }
        self.cpu = cpu
        self.memory = value * multiplier
    }
}

/// Never consult the user's current Docker context or accept a network endpoint.
struct DesktopClient: Sendable {
    let socket: String
    let executable: String
    let environment: [String: String]

    init(environment env: [String: String] = ProcessInfo.processInfo.environment) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        socket = (env["DOCKAIR_HOME"] ?? home + "/.dockair") + "/docker.sock"
        executable =
            env["DOCKAIR_DOCKER"]
            ?? (["/opt/homebrew/bin/docker", "/usr/local/bin/docker"]
                .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/local/bin/docker")
        environment = env.filter { ["HOME", "USER", "PATH", "TMPDIR"].contains($0.key) }
    }

    func arguments(_ args: [String]) throws -> [String] {
        guard socket.hasPrefix("/"), !socket.hasPrefix("//"), executable.hasPrefix("/"),
            !socket.contains(where: { $0.isNewline })
        else { throw APIError(400, "DOCKAIR_HOME and DOCKAIR_DOCKER must be absolute paths.") }
        return ["--host", "unix://" + socket] + args
    }

    func run(_ args: [String]) async throws -> Data {
        let cli = ProcessRunner(binary: executable, environment: environment)
        let result = try await cli.run(try arguments(args))
        guard result.code == 0 else {
            throw APIError(502, "Docker \(args[0]) failed (\(result.code)). Check dockair status and the Docker CLI.")
        }
        // Docker separates the container's stdout and stderr. Include both streams in the tail.
        if args.first == "logs" { return (result.stdout + result.stderr).suffix(256 * 1024) }
        return result.stdout
    }
}

@MainActor @Observable final class Fleet {
    typealias Request = @Sendable ([String]) async throws -> Data
    private let request: Request
    let console = Console()
    private var generation = 0
    private(set) var machines: [Machine] = []
    var selected: String? {
        didSet {
            if selected != oldValue {
                console.reset()
                generation += 1
                samples.removeAll()
                logs = ""
                problem = nil
            }
        }
    }
    var current: Machine? { machines.first { $0.id == selected } }
    private(set) var samples: [Sample] = []
    private(set) var logs = ""
    private(set) var problem: String?
    private(set) var busy = false
    var actionError: String?
    private(set) var checkedAt: Date?
    var summary: InventorySummary? { checkedAt == nil ? nil : InventorySummary(machines) }
    var sidebarStatus: String? {
        guard machines.isEmpty else { return nil }
        if checkedAt != nil { return "No containers" }
        return problem == nil ? "Checking containers…" : "Inventory unavailable"
    }

    init(request: @escaping Request = DesktopClient().run) { self.request = request }

    func watch() async {
        while !Task.isCancelled {
            if !busy { await refresh() }
            do { try await Task.sleep(for: .seconds(2)) } catch { break }
        }
    }

    func refresh() async {
        guard !busy else { return }
        await refreshInventory()
    }

    private func refreshInventory() async {
        // A manual refresh can overtake the background poll. Only the newest result may publish.
        generation += 1
        let ticket = generation
        do {
            let list = try await inventory()
            guard generation == ticket, !Task.isCancelled else { return }
            machines = list
            checkedAt = Date()
            if current == nil { selected = nil }
            if let target = console.target, current?.name != target.name || current?.running != true {
                console.reset()
            }
            problem = nil
            guard let machine = current else { return }
            await update(machine)
        } catch {
            guard generation == ticket, !Task.isCancelled else { return }
            machines = []
            checkedAt = nil
            selected = nil
            problem = error.localizedDescription
        }
    }

    private func inventory() async throws -> [Machine] {
        try Machine.list(await request(["ps", "--all", "--no-trunc", "--format", "json"]))
    }

    func open(_ mode: Console.Mode, for machine: Machine, stream: @escaping Console.Stream) {
        guard !busy, current?.id == machine.id, current?.name == machine.name, current?.running == true else { return }
        console.start(
            mode, machine: machine, inventory: { [weak self] in try await self?.inventory() ?? [] }, stream: stream)
    }

    private func update(_ machine: Machine) async {
        let ticket = generation
        if console.mode == nil {
            do {
                let tail = try await request(["logs", "--tail", "200", machine.id])
                guard ticket == generation, !Task.isCancelled else { return }
                logs = String(decoding: tail, as: UTF8.self)
            } catch {
                guard ticket == generation, !Task.isCancelled else { return }
                logs = ""
                problem = error.localizedDescription
            }
        }
        guard machine.running else { return }
        do {
            let sample = try Sample(await request(["stats", "--no-stream", "--format", "json", machine.id]))
            guard ticket == generation, !Task.isCancelled else { return }
            samples.append(sample)
            if samples.count > 90 { samples.removeFirst() }
        } catch {
            if ticket == generation && !Task.isCancelled { problem = error.localizedDescription }
        }
    }

    func inspect(_ machine: Machine) async throws -> ContainerFacts {
        let data = try await request(["container", "inspect", machine.id])
        guard current?.id == machine.id else { throw CancellationError() }
        return try ContainerFacts(data: data, expectedID: machine.id)
    }

    enum Action: String {
        case start, stop, restart, remove
        var command: String { self == .remove ? "rm" : rawValue }
        var verb: String { rawValue.capitalized }
        func allowed(_ machine: Machine) -> Bool {
            machine.controllable && machine.running == (self == .stop || self == .restart)
        }
    }

    func projects() async throws -> [ComposeProject] {
        try ComposeProject.parse(await request(ComposeProject.arguments))
    }

    func apply(_ plan: ComposeProject.Plan) async throws {
        guard !busy, selected == nil else { throw APIError(409, "Return to Compose and confirm again.") }
        busy = true
        generation += 1
        let ticket = generation
        defer { busy = false }
        var completed = Set<String>()
        for member in plan.targets {
            do {
                try Task.checkCancellation()
                let current = try await projects()
                try plan.verify(current, completed: completed)
                guard generation == ticket, selected == nil else { throw CancellationError() }
                try Task.checkCancellation()
                _ = try await request([plan.action.command, member.id])
                completed.insert(member.id)
            } catch {
                throw APIError(
                    409,
                    "\(completed.count) of \(plan.targets.count) confirmed. Stopped at \(member.name): \(error.localizedDescription) Check current state before trying again."
                )
            }
        }
    }

    /// Re-read identity and state after the user confirms. Never reverse the requested action on stale state.
    func change(_ machine: Machine, action requested: Action? = nil) async {
        let action = requested ?? (machine.running ? Action.stop : .start)
        guard !busy, action.allowed(machine), current?.id == machine.id else { return }
        console.reset()
        actionError = nil
        busy = true
        generation += 1
        let ticket = generation
        defer { busy = false }
        do {
            let live = try await inventory()
            guard generation == ticket, selected == machine.id, let same = live.first(where: { $0.id == machine.id }),
                same.state == machine.state, same.name == machine.name
            else {
                throw APIError(409, "The container changed. Refresh and confirm again.")
            }
            try Task.checkCancellation()
            _ = try await request([action.command, machine.id])
            await refreshInventory()
        } catch {
            actionError = error.localizedDescription
            if generation == ticket && selected == machine.id { problem = actionError }
        }
    }
}
