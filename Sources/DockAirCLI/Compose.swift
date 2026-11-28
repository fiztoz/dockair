import ArgumentParser
import Darwin
import DockAirCore
import Foundation

struct Compose: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Manage Compose projects and run commands in their services through DockAir.",
        subcommands: [
            ComposeUp.self, ComposeDown.self, ComposeStart.self, ComposeStop.self, ComposeRestart.self,
            ComposeBuild.self,
            ComposeWatch.self, ComposePS.self, ComposeExec.self, ComposeAttach.self, ComposeRun.self, ComposePod.self,
        ])
    @OptionGroup var project: ComposeOptions
}

private enum ComposeAction: String { case up, down, start, stop, build, watch }

private struct ComposeLifecycleArguments: ParsableArguments {
    @OptionGroup var project: ComposeOptions
    @Argument(help: "Services to build, start, stop or watch. Starting a service includes its dependencies.")
    var services: [String] = []
}

private protocol ComposeLifecycleCommand: AsyncParsableCommand {
    static var action: ComposeAction { get }
    var arguments: ComposeLifecycleArguments { get }
}

extension ComposeLifecycleCommand {
    static var configuration: CommandConfiguration { CommandConfiguration(commandName: action.rawValue) }
    func run() async throws { try await arguments.project.run(Self.action, services: arguments.services) }
}

private struct ComposeUp: ComposeLifecycleCommand {
    static let action = ComposeAction.up
    @OptionGroup var arguments: ComposeLifecycleArguments
    @Flag(name: .customLong("no-deps"), help: "Start or update only the named services.")
    var noDeps = false
    @Option(
        parsing: .unconditional,
        help: "Maximum seconds for a dependency or project readiness wait. Zero waits indefinitely.")
    var waitTimeout: Int64 = 0

    func run() async throws {
        guard waitTimeout >= 0 else { throw ValidationError("--wait-timeout must be a non-negative integer") }
        try await arguments.project.run(.up, services: arguments.services, noDeps: noDeps, waitTimeout: waitTimeout)
    }
}
private struct ComposeDown: ComposeLifecycleCommand {
    static let action = ComposeAction.down
    @OptionGroup var arguments: ComposeLifecycleArguments
    @Flag(help: "Remove DockAir service containers whose services are no longer declared in this project.")
    var removeOrphans = false

    func run() async throws {
        try await arguments.project.run(.down, services: arguments.services, removeOrphans: removeOrphans)
    }
}
private struct ComposeStart: ComposeLifecycleCommand {
    static let action = ComposeAction.start
    static let configuration = CommandConfiguration(
        commandName: "start", abstract: "Start existing service containers.")
    @OptionGroup var arguments: ComposeLifecycleArguments
    @Option(
        parsing: .unconditional,
        help: "Maximum seconds for a dependency or project readiness wait. Nonpositive values wait indefinitely.")
    var waitTimeout: Int64 = 0

    func run() async throws {
        try await arguments.project.run(.start, services: arguments.services, waitTimeout: max(0, waitTimeout))
    }
}
private struct ComposeStop: ComposeLifecycleCommand {
    static let action = ComposeAction.stop
    @OptionGroup var arguments: ComposeLifecycleArguments
}
private struct ComposeBuild: ComposeLifecycleCommand {
    static let action = ComposeAction.build
    static let configuration = CommandConfiguration(
        commandName: "build", abstract: "Build images for the named services or for all active services.")
    @OptionGroup var arguments: ComposeLifecycleArguments
    @Option(
        help:
            "Select a Buildx builder for this build. Defaults to BUILDX_BUILDER or the DockAir gateway's default builder."
    )
    var builder: String?

    func run() async throws {
        try await arguments.project.run(.build, services: arguments.services, builder: builder)
    }
}
private struct ComposeWatch: ComposeLifecycleCommand {
    static let action = ComposeAction.watch
    @OptionGroup var arguments: ComposeLifecycleArguments
}

private struct ComposeRestart: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "restart", abstract: "Restart existing service containers and their opted-in dependents.")
    @ParentCommand var compose: Compose
    @OptionGroup var input: ComposeProjectOptions<ComposeRestart>
    @Flag(name: .customLong("no-deps"), help: "Only restart the named services.")
    var noDeps = false
    @Argument(help: "Services to restart. Defaults to all active services.") var services: [String] = []

    func run() async throws {
        let options = compose.project
        guard
            !options.detach && !options.wait && !options.volumes && !options.build && !options.noBuild
                && !options.noUp && !options.watch && options.scale.isEmpty
        else { throw ValidationError("restart accepts project options and --no-deps") }
        let input = options.input.appending(input)
        let services = self.services
        let noDeps = self.noDeps
        try await cancellable {
            let runner = ProcessRunner(binary: "docker", environment: ProcessInfo.processInfo.environment)
            let pod = try await composeEnginePodProject(socket: input.options.socketPath)
            let project: ComposeProject
            if services.isEmpty || noDeps {
                let data = try await runner.checked(
                    input.configArguments(services: services, resolveEnvFiles: false), stdin: .standardInput)
                project = try composeRestartProject(
                    JSON.decode(data), selecting: services.isEmpty ? nil : Set(services), enginePodProject: pod)
            } else {
                project = try await input.projectForNamedServices(
                    services, runner: runner, restartDependents: true, enginePodProject: pod)
            }
            let engine = ComposeOrchestrator(project: project, socket: input.options.socketPath)
            try await engine.run(.restart(services: services, noDeps: noDeps))
            print("Restarted \(services.isEmpty ? project.name : services.joined(separator: ", ")).")
        }
    }
}

// Docker's restart loads existing identities and dependency rules without resolving service
// env_files. Startup-only configuration belongs to the already created container. Preserve
// lifecycle hooks/providers for the model to reject until the executor can honor them.
private func composeRestartProject(_ model: JSON, selecting names: Set<String>?, enginePodProject: String? = nil) throws
    -> ComposeProject
{
    var definitions: [String: JSON] = [:]
    for (name, service) in model["services"].object where names?.contains(name) ?? true {
        var identity = service.object.filter {
            ["container_name", "scale", "image", "pre_stop", "post_start", "provider"].contains($0.key)
        }
        // The restart model references observed containers by ID and owns no network resources.
        identity["network_mode"] = "none"
        if identity["image"] == nil && service["build"] != .null {
            identity["image"] = .string(model["name"].string + "-" + name)
        }
        if service["deploy"]["replicas"] != .null { identity["deploy"] = ["replicas": service["deploy"]["replicas"]] }
        identity["depends_on"] = .object(
            service["depends_on"].object.filter { source, edge in
                edge["restart"].bool && (names?.contains(source) ?? (model["services"][source] != .null))
            })
        definitions[name] = .object(identity)
    }
    let restart: JSON = ["name": model["name"], "services": .object(definitions)]
    return try ComposeProject(config: restart.data(), enginePodProject: enginePodProject)
}

private struct ComposePS: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "ps", abstract: "List project service containers.")
    @ParentCommand var compose: Compose
    @OptionGroup var input: ComposeProjectOptions<ComposePS>
    @Flag(name: .shortAndLong, help: "Include stopped containers.") var all = false
    @Flag(name: .shortAndLong, help: "Print container IDs.") var quiet = false
    @Argument(help: "Services to list. Defaults to all active services.") var services: [String] = []

    func run() async throws {
        let flags = compose.project
        guard
            !flags.detach && !flags.wait && !flags.volumes && !flags.build && !flags.noBuild
                && !flags.noUp && !flags.watch && flags.scale.isEmpty
        else {
            throw ValidationError("ps accepts project options, --all and --quiet")
        }
        let input = flags.input.appending(input)
        let runner = ProcessRunner(binary: "docker", environment: ProcessInfo.processInfo.environment)
        let config = try await runner.checked(
            input.configArguments(services: services, resolveEnvFiles: false), stdin: .standardInput)
        let socket = input.options.socketPath
        let pod = try await composeEnginePodProject(socket: socket)
        let project = try composeRestartProject(
            JSON.decode(config), selecting: services.isEmpty ? nil : Set(services), enginePodProject: pod)
        let rows = try await ComposeOrchestrator(project: project, socket: socket).listContainers(all: all)
        if !quiet { print("NAME\tSERVICE\tSTATUS") }
        for row in rows {
            print(quiet ? row.id : [row.name, row.service, row.status].joined(separator: "\t"))
        }
    }
}

struct ComposeAttach: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "attach", abstract: "Attach to the main process in a running service.")
    @ParentCommand var compose: Compose
    @OptionGroup var input: ComposeProjectOptions<ComposeAttach>
    @Option(help: "Select a numbered replica. Zero selects the first running replica.")
    var index: Int = 0
    @Option(help: "Set the key sequence that detaches from the service terminal.") var detachKeys: String?
    @Flag(inversion: .prefixedNo, help: "Forward standard input to the service.")
    var stdin = true
    @Flag(name: .customLong("sig-proxy"), inversion: .prefixedNo, help: "Forward signals to the service.")
    var signalProxy = true
    @Argument(help: "Running service name.") var service: String

    func run() async throws {
        let parent = compose.project
        guard
            !parent.detach && !parent.wait && !parent.volumes && !parent.build && !parent.noBuild
                && !parent.noUp && !parent.watch && parent.scale.isEmpty
        else { throw ValidationError("attach accepts project and attachment options") }
        guard index >= 0 else { throw ValidationError("--index must be non-negative") }
        let input = parent.input.appending(input)
        let env = ProcessInfo.processInfo.environment
        let docker = try executablePath("docker")
        let project: String
        if let name = input.projectName ?? env["COMPOSE_PROJECT_NAME"], !name.isEmpty {
            project = name.lowercased()
        } else {
            let config = try await ProcessRunner(binary: docker, environment: env).checked(
                input.configArguments(services: [], resolveEnvFiles: false), stdin: .standardInput)
            project = try JSON.decode(config)["name"].string
        }
        let socket = input.options.socketPath
        let id = try await composeAttachTarget(socket: socket, project: project, service: service, index: index)
        var args = ["--host", "unix://" + socket, "attach"]
        if !stdin { args.append("--no-stdin") }
        args.append("--sig-proxy=" + String(signalProxy))
        if let detachKeys { args += ["--detach-keys", detachKeys] }
        try replaceWithDocker(docker, arguments: args + ["--", id])
    }
}

private struct ComposeExec: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "exec", abstract: "Execute a command in a running service.")
    @ParentCommand var compose: Compose
    @OptionGroup var input: ComposeProjectOptions<ComposeExec>
    @Flag(name: [.customShort("d"), .long], help: "Run the command in the background.")
    var detach = false
    @Flag(name: [.customShort("T"), .customLong("no-tty")], help: "Disable pseudo-TTY allocation.")
    var noTTY = false
    @Option(
        name: [.customShort("e"), .customLong("env")], help: "Set a command environment variable. Can be repeated.")
    var environment: [String] = []
    @Option(name: [.customShort("u"), .long], help: "Run as this user or user:group.")
    var user: String?
    @Option(name: [.customShort("w"), .long], help: "Set the working directory in the service.")
    var workdir: String?
    @Option(help: "Run the command in this numbered service container, starting at 1.")
    var index: Int = 1
    @Argument(help: "Running service name.") var service: String
    @Argument(parsing: .captureForPassthrough, help: "Command and arguments to execute in the service.")
    var command: [String] = []

    func run() async throws {
        guard !command.isEmpty else { throw ValidationError("exec requires a command") }
        guard index > 0 else { throw ValidationError("--index must be a positive integer") }
        let project = compose.project
        guard
            !project.wait && !project.volumes && !project.build && !project.noBuild && !project.noUp && !project.watch
                && project.scale.isEmpty
        else { throw ValidationError("exec does not take lifecycle flags other than --detach") }
        let input = project.input.appending(input)
        let docker = try executablePath("docker")
        let config = try await ProcessRunner(binary: docker, environment: ProcessInfo.processInfo.environment)
            .checked(input.configArguments(services: [service]), stdin: .standardInput)
        let socket = input.options.socketPath
        let pod = try await composeEnginePodProject(socket: socket)
        let engine = try ComposeOrchestrator(
            project: ComposeProject(config: config, enginePodProject: pod), socket: socket)
        let id = try await engine.runningContainerID(for: service, index: index)
        var args = ["--host", "unix://" + socket, "exec"]
        if detach || project.detach { args.append("--detach") } else { args.append("--interactive") }
        if !noTTY && isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1 { args.append("--tty") }
        for entry in environment { args += ["--env", entry] }
        if let user { args += ["--user", user] }
        if let workdir { args += ["--workdir", workdir] }
        args += ["--", id] + command

        // Inherit the caller's streams, terminal, signal handling and guest exit status.
        try replaceWithDocker(docker, arguments: args)
    }
}

func replaceWithDocker(_ binary: String, arguments: [String]) throws -> Never {
    var argv = ([binary] + arguments).map { strdup($0) } + [nil]
    defer { for pointer in argv { free(pointer) } }
    guard argv.dropLast().allSatisfy({ $0 != nil }) else { throw POSIXError(.ENOMEM) }
    execv(binary, &argv)
    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}

// ArgumentParser caches an option group by type. Exec pass-through stops parent parsing at
// the verb, so each command needs its own group to accept project options on either side.
struct ComposeProjectOptions<Command>: ParsableArguments {
    @OptionGroup var options: ScopedCommonOptions<Command>
    @Option(
        name: [.customShort("f"), .customLong("file")],
        help: "Compose file or - for stdin. Repeat to merge files in order.")
    var files: [String] = []
    @Option(name: .customLong("profile"), help: "Enable a Compose service profile. Can be repeated.")
    var profiles: [String] = []
    @Option(name: .customLong("env-file"), help: "Read Compose interpolation variables from a file. Can be repeated.")
    var envFiles: [String] = []
    @Option(help: "Base directory for Compose project discovery and relative paths.")
    var projectDirectory: String?
    @Option(name: [.customShort("p"), .long], help: "Override the Compose project name.")
    var projectName: String?

    func appending<Subcommand>(_ next: ComposeProjectOptions<Subcommand>) -> Self {
        var merged = self
        merged.options.dataDir = next.options.dataDir ?? options.dataDir
        merged.options.socket = next.options.socket ?? options.socket
        merged.options.containerBin = next.options.containerBin ?? options.containerBin
        merged.files += next.files
        merged.profiles += next.profiles
        merged.envFiles += next.envFiles
        merged.projectDirectory = next.projectDirectory ?? projectDirectory
        merged.projectName = next.projectName ?? projectName
        return merged
    }

    func configArguments(services: [String], resolveEnvFiles: Bool = true) -> [String] {
        var args = ["--host", "unix://" + options.socketPath, "compose"]
        for file in files { args += ["-f", file] }
        for file in envFiles { args += ["--env-file", file] }
        for profile in profiles { args += ["--profile", profile] }
        if let projectDirectory { args += ["--project-directory", projectDirectory] }
        if let projectName { args += ["-p", projectName] }
        args += ["config", "--format", "json"]
        if !resolveEnvFiles { args.append("--no-env-resolution") }
        if !services.isEmpty { args += ["--"] + services }
        return args
    }

    /// A targeted config omits reverse dependencies and other users of the same volume.
    /// Ask Compose for their active declarations without resolving unrelated env files.
    func projectForNamedServices(
        _ services: [String], runner: ProcessRunner, scaleOverrides: [String: Int] = [:],
        restartDependents: Bool = false, runEnvironment: Set<String> = [], oneOffWithoutDeps: Bool = false,
        loadWatchIgnores: Bool = false, buildRecipesOnly: Bool = false, enginePodProject: String? = nil,
        includeInactiveServiceNames: Bool = false
    ) async throws
        -> ComposeProject
    {
        let metadataOptions = ["--no-env-resolution", "--no-consistency"]
        let active =
            buildRecipesOnly
            ? configArguments(services: [], resolveEnvFiles: false)
            : configArguments(services: []) + metadataOptions
        func project(input: FileHandle? = nil, offset: UInt64 = 0, knownActive: Data? = nil) async throws
            -> ComposeProject
        {
            func read(_ args: [String]) async throws -> Data {
                try input?.seek(toOffset: offset)
                return try await runner.checked(args, stdin: input)
            }
            func withAllProfileMetadata(_ result: ComposeProject) async throws -> ComposeProject {
                guard result.needsBuildProviders || includeInactiveServiceNames else { return result }
                var all = self
                all.profiles = ["*"]
                var resolved = result
                let data = try await read(all.configArguments(services: []) + metadataOptions)
                if includeInactiveServiceNames {
                    try resolved.includeDeclaredServiceNames(from: data)
                } else {
                    try resolved.includeBuildProviders(from: data)
                }
                return resolved
            }
            if buildRecipesOnly {
                let data: Data
                if let knownActive { data = knownActive } else { data = try await read(active) }
                return try await withAllProfileMetadata(ComposeProject.buildProject(config: data))
            }
            let args = configArguments(services: services, resolveEnvFiles: !restartDependents)
            var selected = try await read(args)
            var model = try JSON.decode(selected)
            if let target = services.first, !runEnvironment.isEmpty {
                try input?.seek(toOffset: offset)
                let values = try await composeRunInheritedEnvironment(
                    runEnvironment, runner: runner, arguments: configArguments(services: []) + metadataOptions,
                    input: input)
                for (key, value) in values {
                    // This is a canonical Compose document. Its loader decodes doubled literal dollars.
                    model["services"][target]["environment"][key] = .string(
                        value.replacingOccurrences(of: "$", with: "$$", options: .literal))
                }
                selected = try model.data()
            }
            let targetOnly = oneOffWithoutDeps ? services.first : nil
            if !restartDependents {
                let targeted = try ComposeProject(
                    config: selected, loadWatchIgnores: loadWatchIgnores, scaleOverrides: scaleOverrides,
                    serviceWithoutDependencies: targetOnly, enginePodProject: enginePodProject,
                    allowEmpty: includeInactiveServiceNames)
                guard
                    !services.isEmpty
                        && (!targeted.volumes.isEmpty
                            || targeted.services.contains(where: { $0.replicas > 1 || $0.hasCustomContainerName }))
                else { return try await withAllProfileMetadata(targeted) }
            }
            var views: [Data] = []
            if let knownActive { views.append(knownActive) } else { views.append(try await read(active)) }
            // A named service enables its profiles. Include their other volume consumers without
            // executing those services or losing profiles set by the caller's project .env.
            let targetProfiles = Set(services.flatMap { model["services"][$0]["profiles"].strings }).subtracting(
                profiles)
            if !targetProfiles.isEmpty && !profiles.contains("*") {
                var expanded = self
                expanded.profiles += targetProfiles.sorted()
                views.append(try await read(expanded.configArguments(services: []) + metadataOptions))
            }
            if restartDependents {
                var dependents: [String: Set<String>] = [:]
                for data in views {
                    let view = try JSON.decode(data)
                    guard view["name"] == model["name"] else {
                        throw ValidationError("Compose project name changed while resolving restart dependents")
                    }
                    for (name, service) in view["services"].object {
                        for (source, rule) in service["depends_on"].object where rule["restart"].bool {
                            dependents[source, default: []].insert(name)
                        }
                    }
                }
                var selected = Set(services)
                var pending = services
                while let name = pending.popLast() {
                    for dependent in dependents[name, default: []] where selected.insert(dependent).inserted {
                        pending.append(dependent)
                    }
                }
                if selected == Set(services) {
                    return try composeRestartProject(model, selecting: selected, enginePodProject: enginePodProject)
                }
                // Reuse Docker's project directory, active profiles and file resolution for
                // the reverse closure. It may include prerequisites, filtered by restart itself.
                let data = try await read(configArguments(services: selected.sorted(), resolveEnvFiles: false))
                return try composeRestartProject(
                    JSON.decode(data), selecting: selected, enginePodProject: enginePodProject)
            }
            return try await withAllProfileMetadata(
                ComposeProject(
                    config: selected, loadWatchIgnores: loadWatchIgnores, volumeUsageConfigs: views,
                    scaleOverrides: scaleOverrides, serviceWithoutDependencies: targetOnly,
                    enginePodProject: enginePodProject))
        }
        if !files.isEmpty && !files.contains("-") { return try await project() }

        // With implicit files, only Compose knows whether discovery or .env selects stdin.
        // A child shares a regular descriptor's seek offset. An unread byte proves that it
        // found its files elsewhere; callers' piped data and terminal input stay untouched.
        guard let temporary = tmpfile() else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { fclose(temporary) }
        let spool = FileHandle(fileDescriptor: fileno(temporary), closeOnDealloc: false)
        guard fcntl(spool.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if files.isEmpty {
            try spool.write(contentsOf: Data([0x20]))
            try spool.seek(toOffset: 0)
            let usage: Result<Data, Error>
            do { usage = .success(try await runner.checked(active, stdin: spool)) } catch { usage = .failure(error) }
            try Task.checkCancellation()
            if try spool.offset() == 0 { return try await project(knownActive: usage.get()) }
        }
        if let offset = try? FileHandle.standardInput.offset() {
            return try await project(input: .standardInput, offset: offset)
        }

        // For a non-seekable Compose source, replay only this input using an immediately
        // unlinked temporary file. Keep the original file arguments and project directory.
        try spool.truncate(atOffset: 0)
        try spool.seek(toOffset: 0)
        let status = try await ProcessRunner(binary: "/bin/cat").stream(
            [], timeout: .seconds(30), stdin: .standardInput
        ) {
            channel, data in
            if channel == 1 { try spool.write(contentsOf: data) }
        }
        guard status == 0 else { throw ValidationError("could not read Compose input") }
        return try await project(input: spool)
    }
}

struct ComposeOptions: ParsableArguments {
    @OptionGroup var input: ComposeProjectOptions<Compose>
    @Flag(
        name: [.customShort("d"), .long],
        help: "Run services in the background. Use up --watch for foreground file watching.")
    var detach = false
    @Flag(
        help: "Wait for completion dependencies to exit successfully and for other services to be healthy or running.")
    var wait = false
    @Flag(
        name: [.customShort("v"), .long],
        help: "Also remove project volumes and unused anonymous service volumes on down.")
    var volumes = false
    @Flag(help: "Build local service images before starting the project.")
    var build = false
    @Flag(name: .customLong("no-build"), help: "Start the project without building any service images.")
    var noBuild = false
    @Flag(name: .customLong("no-up"), help: "Watch services that are already running.")
    var noUp = false
    @Flag(help: "Watch for source changes after starting the project in the foreground.")
    var watch = false
    @Option(help: "Set SERVICE=COUNT for this up. Repeat to scale several services.")
    var scale: [String] = []

    fileprivate func run(
        _ action: ComposeAction, services: [String], builder: String? = nil, removeOrphans: Bool = false,
        noDeps: Bool = false, waitTimeout: Int64 = 0
    ) async throws {
        let watching = action == .watch || action == .up && watch
        guard action != .down || services.isEmpty else {
            throw ValidationError("down does not take service names")
        }
        guard action == .watch || !noUp else { throw ValidationError("--no-up applies only to watch") }
        guard action == .up || !watch else { throw ValidationError("--watch applies only to up") }
        guard action == .up || (!build && !noBuild) else {
            throw ValidationError("--build and --no-build apply only to up")
        }
        guard action == .up || scale.isEmpty else { throw ValidationError("--scale applies only to up") }
        var overrides: [String: Int] = [:]
        for assignment in scale {
            let parts = assignment.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, let count = Int(parts[1]), count >= 0 else {
                throw ValidationError("--scale requires SERVICE=COUNT with a nonnegative integer count")
            }
            overrides[String(parts[0])] = count
        }
        let scaleOverrides = overrides
        let mode: ComposeBuildMode = build ? .always : noBuild ? .never : .automatic
        switch action {
        case .up:
            guard !volumes else { throw ValidationError("--volumes applies only to down") }
            guard !watch || !wait else { throw ValidationError("--wait cannot be combined with --watch") }
            guard detach != watch else {
                throw ValidationError("use up -d to run in the background or up --watch to watch in the foreground")
            }
            guard !build || !noBuild else { throw ValidationError("--build and --no-build are mutually exclusive") }
        case .down:
            guard !detach && !wait else { throw ValidationError("down does not take --detach or --wait") }
        case .start:
            guard !detach && !volumes else { throw ValidationError("start does not take --detach or --volumes") }
        case .stop:
            guard !detach && !wait && !volumes else {
                throw ValidationError("stop does not take --detach, --wait or --volumes")
            }
        case .build:
            guard !detach && !wait && !volumes else {
                throw ValidationError("build does not take --detach, --wait or --volumes")
            }
        case .watch:
            guard !detach && !volumes && !wait else {
                throw ValidationError("watch does not take --detach, --volumes or --wait")
            }
        }
        let input = self.input
        let socket = input.options.socketPath
        // Compose activates named services' profiles and returns their dependencies and referenced resources.
        // Watch selects rules on the resolved project and can reuse image recipes from its other services.
        let namedBuild = action == .build && !services.isEmpty
        let selectByName = namedBuild || action == .start || action == .stop || (action == .up && (!watch || noDeps))
        let arguments = input.configArguments(services: selectByName ? services : [], resolveEnvFiles: !namedBuild)
        let watchStart = !noUp
        let wait = self.wait
        let volumes = self.volumes
        do {
            try await cancellable {
                let runner = ProcessRunner(binary: "docker", environment: ProcessInfo.processInfo.environment)
                let pod = try await action == .build ? nil : composeEnginePodProject(socket: socket)
                let project: ComposeProject
                if action == .up || watching || removeOrphans || (action == .build && services.isEmpty) {
                    project = try await input.projectForNamedServices(
                        selectByName ? services : [], runner: runner, scaleOverrides: scaleOverrides,
                        loadWatchIgnores: watching, buildRecipesOnly: action == .build, enginePodProject: pod,
                        includeInactiveServiceNames: removeOrphans)
                } else if namedBuild {
                    var all = input
                    all.profiles = ["*"]
                    let data = try await runner.checked(
                        all.configArguments(services: [], resolveEnvFiles: false) + ["--no-consistency"],
                        stdin: .standardInput)
                    project = try ComposeProject.buildProject(config: data, names: Set(services))
                } else {
                    let data = try await runner.checked(arguments, stdin: .standardInput)
                    project = try ComposeProject(
                        config: data, loadWatchIgnores: watching, scaleOverrides: scaleOverrides, enginePodProject: pod)
                }
                if action == .build && project.services.isEmpty {
                    print("No services to build.")
                    return
                }
                if project.hasLocalFileModes && (action == .up || watching) {
                    FileHandle.standardError.write(
                        Data(
                            "Local Compose file grants are read-only and readable by every process in the granted service.\n"
                                .utf8))
                }
                let engine = ComposeOrchestrator(project: project, socket: socket, builder: builder)
                if watching {
                    try await engine.watch(
                        services: services, start: watchStart, build: action == .watch ? .always : mode, wait: wait,
                        noDeps: noDeps, waitTimeout: waitTimeout)
                    return
                }
                switch action {
                case .up:
                    try await engine.run(
                        .up(wait: wait, build: mode, only: noDeps ? services : [], waitTimeout: waitTimeout))
                    print("Project \(project.name) started.")
                case .down:
                    try await engine.run(
                        removeOrphans ? .downRemovingOrphans(volumes: volumes) : volumes ? .downWithVolumes : .down)
                    print("Project \(project.name) removed.")
                case .start:
                    try await engine.run(.start(wait: wait, services: services, waitTimeout: waitTimeout))
                    print("Started \(services.isEmpty ? project.name : services.joined(separator: ", ")).")
                case .stop:
                    try await engine.run(.stop(services: services))
                    print("Stopped \(services.isEmpty ? project.name : services.joined(separator: ", ")).")
                case .build:
                    try await engine.run(.build(services: services))
                    if services.isEmpty {
                        print("Project \(project.name) built.")
                    } else {
                        print("Built \(services.joined(separator: ", ")).")
                    }
                case .watch: break
                }
            }
        } catch is CancellationError {
            if !watching { throw CancellationError() }
        }
    }
}
