import ArgumentParser
import Darwin
import DockAirCore
import Foundation

extension DockAir {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        // ArgumentParser's flags support bare/inverted spellings. Docker also accepts
        // --flag=value. Translate only for attach so a service command's argv stays literal.
        if arguments.first == "compose",
            arguments.contains(where: { $0.hasPrefix("--sig-proxy=") || $0.hasPrefix("--no-stdin=") })
        {
            let end = arguments.firstIndex(of: "--") ?? arguments.endIndex
            let expanded = arguments.enumerated().map { offset, argument in
                guard offset < end, let equal = argument.firstIndex(of: "=") else { return argument }
                let flag = String(argument[..<equal])
                guard flag == "--sig-proxy" || flag == "--no-stdin" else { return argument }
                switch argument[argument.index(after: equal)...] {
                case "1", "t", "T", "TRUE", "true", "True": return flag
                case "0", "f", "F", "FALSE", "false", "False":
                    return flag == "--sig-proxy" ? "--no-sig-proxy" : "--stdin"
                default: return argument
                }
            }
            if (try? parseAsRoot(expanded)) is ComposeAttach {
                await main(expanded)
                return
            }
        }
        let joinedEmpty = "--entrypoint="
        guard arguments.first == "compose", arguments.contains(joinedEmpty) else {
            await main(arguments)
            return
        }
        // ArgumentParser treats --entrypoint= as an option without a value. Locate
        // the service and its passthrough argv with the real command parser before
        // expanding the option to the two tokens --entrypoint and an empty string.
        let probe = arguments.map { $0 == joinedEmpty ? "--entrypoint=probe" : $0 }
        guard let run = (try? parseAsRoot(probe)) as? ComposeRun else {
            await main(arguments)
            return
        }
        let serviceAndCommand = arguments.suffix(run.command.count + 1)
        let options = arguments.dropLast(serviceAndCommand.count).flatMap {
            $0 == joinedEmpty ? ["--entrypoint", ""] : [$0]
        }
        await main(options + serviceAndCommand)
    }
}

struct ComposeRun: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run", abstract: "Run a one-off command using a service's configuration.")
    @ParentCommand var compose: Compose
    @OptionGroup var input: ComposeProjectOptions<ComposeRun>
    @Flag(name: [.customShort("d"), .long], help: "Start in the background and print the container ID.")
    var detach = false
    @Flag(name: .customLong("rm"), help: "Remove the one-off container when it exits.")
    var autoRemove = false
    @Flag(name: .customLong("no-deps"), help: "Skip starting the service's dependencies.")
    var noDeps = false
    @Flag(name: [.customShort("P"), .customLong("service-ports")], help: "Publish the configured service ports.")
    var servicePorts = false
    @Flag(name: .customLong("use-aliases"), help: "Use the service's network aliases.")
    var useAliases = false
    @Flag(name: [.customShort("T"), .customLong("no-tty")], help: "Disable pseudo-TTY allocation.")
    var noTTY = false
    @Flag(name: [.customShort("t"), .customLong("tty")], help: "Allocate a pseudo-TTY.")
    var tty = false
    @Flag(name: [.customShort("i"), .long], inversion: .prefixedNo, help: "Keep the container's standard input open.")
    var interactive = true
    @Flag(help: "Build the service image before starting the command.")
    var build = false
    @Option(
        name: [.customShort("e"), .customLong("env")],
        help: "Set KEY=VALUE or inherit KEY from the project environment.")
    var environment: [String] = []
    @Option(name: [.customShort("u"), .long], help: "Run as the specified user or user:group.")
    var user: String?
    @Option(name: [.customShort("w"), .long], help: "Set the guest working directory.")
    var workdir: String?
    @Option(help: "Override the entrypoint. Use quotes to group arguments or an empty value to clear it.")
    var entrypoint: String?
    @Option(help: "Assign this name to the one-off container.") var name: String?
    @Argument(help: "Service to use for the one-off container.") var service: String
    @Argument(parsing: .captureForPassthrough, help: "Optional command and arguments, replacing the service command.")
    var command: [String] = []

    func run() async throws {
        let parent = compose.project
        guard
            !parent.wait && !parent.volumes && !parent.noBuild && !parent.noUp && !parent.watch && parent.scale.isEmpty
        else { throw ValidationError("run accepts project options, --build and --detach") }
        guard !tty || !noTTY else { throw ValidationError("--tty and --no-tty cannot be used together") }
        let terminal = tty || (!noTTY && isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1)
        guard !terminal || !interactive || isatty(STDIN_FILENO) == 1 else {
            throw ValidationError("the input device is not a TTY")
        }
        let docker = try executablePath("docker")
        let projectOptions = parent.input.appending(input)
        let socket = projectOptions.options.socketPath
        let detached = detach || parent.detach
        var options = ComposeRunOptions()
        options.command = command
        if let entrypoint { try options.setEntrypoint(entrypoint) }
        options.user = user
        options.workdir = workdir
        options.name = name
        options.autoRemove = autoRemove
        options.noDeps = noDeps
        options.servicePorts = servicePorts
        options.useAliases = useAliases
        options.interactive = interactive
        options.tty = terminal
        options.build = build || parent.build ? .always : .automatic
        let host = ProcessInfo.processInfo.environment
        let overrides = try ComposeRunEnvironment(environment, host: host)
        options.environment = overrides.values
        let run = options
        let selected = service
        let (id, hooks) = try await cancellable {
            let runner = ProcessRunner(binary: docker, environment: host)
            let pod = try await composeEnginePodProject(socket: socket)
            let project = try await projectOptions.projectForNamedServices(
                [selected], runner: runner, runEnvironment: overrides.inherited, oneOffWithoutDeps: run.noDeps,
                enginePodProject: pod)
            let engine = ComposeOrchestrator(project: project, socket: socket)
            let id = try await engine.prepareOneOff(service: selected, options: run)
            let hasHooks = project.services.contains { $0.name == selected && $0.hasPostStartHooks }
            return (id, hasHooks ? engine : nil)
        }

        var args = ["--host", "unix://" + socket, "start"]
        if !detached {
            args.append("--attach")
            if interactive { args.append("--interactive") }
        }
        // cancellable() installed dispatch handlers while dependencies were starting.
        // docker start takes over the terminal and proxies signals to the guest.
        signal(SIGINT, SIG_DFL)
        signal(SIGTERM, SIG_DFL)
        if let hooks {
            try await startOneOffWithHooks(
                docker: docker, arguments: args + ["--", id], engine: hooks, service: selected, id: id,
                attached: !detached)
            return
        }
        do {
            try replaceWithDocker(docker, arguments: args + ["--", id])
        } catch {
            // execv failed locally. The guest has never been handed off to the Docker client.
            // A non-forced removal cannot take down a guest someone started in the meantime.
            _ = try? await requestDaemon(socket: socket, method: "DELETE", path: "/containers/" + id + "?v=1")
            throw error
        }
    }
}

/// Last assignment wins, including an unresolved bare key following an explicit assignment.
struct ComposeRunEnvironment {
    let values: [String: String]
    let inherited: Set<String>

    init(_ assignments: [String], host: [String: String]) throws {
        var explicit: [String: String] = [:]
        var lookup: Set<String> = []
        for assignment in assignments {
            let parts = assignment.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let first = parts.first, !first.isEmpty else {
                throw ValidationError("--env requires a variable name")
            }
            let key = String(first)
            if let value = parts.count == 2 ? String(parts[1]) : host[key] {
                explicit[key] = value
                lookup.remove(key)
            } else {
                explicit.removeValue(forKey: key)
                lookup.insert(key)
            }
        }
        values = explicit
        inherited = lookup
    }
}

/// Compose prints its interpolation environment as sorted KEY=VALUE entries, without escaping
/// newlines inside a value. Bracket each requested key with private entries sorting immediately
/// before and after "KEY=". Dotenv keys cannot contain either '<' or '>'.
func composeRunInheritedEnvironment(
    _ keys: Set<String>, runner: ProcessRunner, arguments: [String], input: FileHandle?
) async throws -> [String: String] {
    let marker = UUID().uuidString
    var environment = runner.environment ?? ProcessInfo.processInfo.environment
    var markers: [String: (String, String)] = [:]
    // Keys outside dotenv syntax have already had their only possible source (the parent
    // environment) checked. Existing process entries with these punctuation prefixes cannot
    // participate in Compose interpolation. Omit them from this read-only projection.
    for key in keys where !key.contains(where: { "<>\n\r".contains($0) }) {
        let lower = key + "<"
        let upper = key + ">"
        for existing in environment.keys where existing.hasPrefix(lower) || existing.hasPrefix(upper) {
            environment.removeValue(forKey: existing)
        }
        environment[lower] = marker
        environment[upper] = marker
        markers[key] = ("\n" + lower + "=" + marker + "\n", upper + "=" + marker + "\n")
    }
    if markers.isEmpty { return [:] }
    let reader = ProcessRunner(binary: runner.binary, environment: environment)
    let data = try await reader.checked(arguments + ["--environment"], stdin: input)
    let listing = "\n" + String(decoding: data, as: UTF8.self)
    var resolved: [String: String] = [:]
    for (key, bounds) in markers {
        guard let start = listing.range(of: bounds.0),
            let end = listing.range(of: bounds.1, range: start.upperBound..<listing.endIndex)
        else { throw ValidationError("Compose could not resolve the requested project environment") }
        let entry = listing[start.upperBound..<end.lowerBound]
        if entry.isEmpty { continue }
        guard entry.hasPrefix(key + "="), entry.hasSuffix("\n") else {
            throw ValidationError("Compose returned an ambiguous environment entry for " + key)
        }
        resolved[key] = String(entry.dropFirst(key.count + 1).dropLast())
    }
    return resolved
}
