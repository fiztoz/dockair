import ArgumentParser
import Darwin
import DockAirCore
import Foundation

struct ComposePod: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pod",
        abstract: "Run Compose services in LinuxPods with shared loopback or project-owned networking.",
        discussion: """
            Each member has its own image and filesystem. Prepare its linux/arm64 image in the local Apple store first.
            By default, two services share loopback. Pass --project-networking to pod up to use Compose networks.
            Use dockair compose build for services with a build recipe. Manage the project through these subcommands.
            """,
        subcommands: [Up.self, Status.self, Exec.self, Logs.self, Port.self, Down.self])
    @ParentCommand var compose: Compose
    @OptionGroup var input: ComposeProjectOptions<ComposePod>

    private func options<Command>(_ local: ComposeProjectOptions<Command>, action: String) throws
        -> ComposeProjectOptions<Compose>
    {
        let global = compose.project
        guard !global.build && !global.noBuild && !global.noUp && !global.watch && !global.wait && global.scale.isEmpty,
            !global.detach || action == "up", !global.volumes || action == "down"
        else { throw ValidationError("compose pod \(action) accepts the options listed in its help") }
        return global.input.appending(input).appending(local)
    }

    private struct Up: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "up", abstract: "Boot the active services in the background using locally prepared images.")
        @ParentCommand var pod: ComposePod
        @OptionGroup var input: ComposeProjectOptions<Up>
        @Option(help: "Number of virtual CPUs per namespace owner's VM.") var cpus = 2
        @Option(name: .customLong("memory-mib"), help: "Memory in MiB per namespace owner's VM.") var memoryMiB = 1024
        @Option(help: "Use this signed PodSupervisor executable.") var supervisor: String?
        @Flag(help: "Prepare this new pod for live replacement of its namespace provider image.")
        var liveReplacement = false
        @Flag(help: "Use project-owned networks, service DNS and IPv4 TCP publishing. Ports default to 0.0.0.0.")
        var projectNetworking = false

        func run() async throws {
            guard !(projectNetworking && liveReplacement) else {
                throw ValidationError("--live-replacement and --project-networking cannot be combined")
            }
            let options = try pod.options(input, action: "up")
            let docker = ProcessRunner(binary: "docker", environment: ProcessInfo.processInfo.environment)
            let config = try await docker.checked(options.configArguments(services: []), stdin: .standardInput)
            let plan = try ComposePodPlan(
                config: config, cpus: cpus, memoryMiB: memoryMiB, projectNetworking: projectNetworking)
            // Compose clients filter containers by their service configuration hash. Hash the exact
            // normalized model we will boot, including projects originally supplied on stdin.
            guard let file = tmpfile() else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { fclose(file) }
            let input = FileHandle(fileDescriptor: fileno(file), closeOnDealloc: false)
            try input.write(contentsOf: config)
            try input.seek(toOffset: 0)
            let hashes = try await docker.checked(
                ["compose", "-p", plan.name, "-f", "-", "--profile", "*", "config", "--hash", "*"], stdin: input)
            var serviceHashes = [String: String]()
            for line in String(decoding: hashes, as: UTF8.self).split(separator: "\n") {
                let fields = line.split(separator: " ")
                guard fields.count == 2, fields[1].count == 64, fields[1].allSatisfy(\.isHexDigit) else {
                    throw ValidationError("Docker Compose returned an invalid service configuration hash")
                }
                serviceHashes[String(fields[0])] = String(fields[1])
            }
            var configuration = plan.configuration
            let workspace = try await PodDevContainerWorkspace.discover(options: options, docker: docker)
            configuration["members"] = .array(
                try configuration["members"].array.map { item in
                    var member = item
                    guard let hash = serviceHashes[member["name"].string] else {
                        throw ValidationError("Docker Compose did not hash pod service " + member["name"].string)
                    }
                    member["configHash"] = .string(hash)
                    workspace?.label(&member)
                    return member
                })
            var args = supervisor.map { ["--supervisor", $0] } ?? []
            if liveReplacement { args.append("--live-replacement") }
            try pod.launch(
                "up", directory: options.options.directory, project: plan.name, arguments: args,
                payload: configuration.data())
        }
    }

    private struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "status", abstract: "Print the pod's live status.")
        @ParentCommand var pod: ComposePod
        @OptionGroup var input: ComposeProjectOptions<Status>
        func run() async throws { try await pod.control("status", input: input) }
    }

    private struct Logs: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "logs", abstract: "Read a pod service's output.")
        @ParentCommand var pod: ComposePod
        @OptionGroup var input: ComposeProjectOptions<Logs>
        @Argument(help: "Pod service name.") var service: String
        func run() async throws { try await pod.control("logs", input: input, arguments: ["--service", service]) }
    }

    private struct Port: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "port", abstract: "Print the host address and port bound to a service's target TCP port.")
        @ParentCommand var pod: ComposePod
        @OptionGroup var input: ComposeProjectOptions<Port>
        @Argument(help: "Pod service name.") var service: String
        @Argument(help: "Target TCP port in the service.") var target: Int
        func run() async throws {
            guard (1...65535).contains(target) else { throw ValidationError("target TCP port must be 1–65535") }
            try await pod.control("port", input: input, arguments: ["--service", service, "--target", String(target)])
        }
    }

    private struct Exec: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "exec", abstract: "Execute a noninteractive command in a pod service.")
        @ParentCommand var pod: ComposePod
        @OptionGroup var input: ComposeProjectOptions<Exec>
        @Argument(help: "Pod service name.") var service: String
        @Argument(parsing: .captureForPassthrough, help: "Command and arguments in the guest.") var command: [String] =
            []
        func run() async throws {
            guard !command.isEmpty else { throw ValidationError("compose pod exec requires a command") }
            try await pod.control("exec", input: input, arguments: ["--service", service, "--"] + command)
        }
    }

    private struct Down: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "down", abstract: "Stop the pod and remove its member roots. Named volumes persist.")
        @ParentCommand var pod: ComposePod
        @OptionGroup var input: ComposeProjectOptions<Down>
        @Flag(name: [.customShort("v"), .long], help: "Also remove this pod project's named volumes.")
        var volumes = false
        func run() async throws {
            try await pod.control(
                "down", input: input, arguments: volumes || pod.compose.project.volumes ? ["--volumes"] : [])
        }
    }

    private func control<Command>(_ action: String, input: ComposeProjectOptions<Command>, arguments: [String] = [])
        async throws
    {
        let options = try options(input, action: action)
        let name: String
        if let explicit = options.projectName {
            // A project can still be inspected or removed after its source files have been deleted.
            name = explicit
        } else {
            let config = try await ProcessRunner(binary: "docker", environment: ProcessInfo.processInfo.environment)
                .checked(
                    options.configArguments(services: [], resolveEnvFiles: false) + ["--no-consistency"],
                    stdin: .standardInput)
            name = try JSON.decode(config)["name"].string
        }
        try ComposePodPlan.validateProjectName(name)
        try launch(action, directory: options.options.directory, project: name, arguments: arguments)
    }

    private func launch(_ action: String, directory: String, project: String, arguments: [String], payload: Data? = nil)
        throws -> Never
    {
        let invocation = try URL(fileURLWithPath: executablePath(CommandLine.arguments[0]))
        let executable = invocation.resolvingSymlinksInPath()
        let host = try podHostLocation(
            executable: executable, override: ProcessInfo.processInfo.environment["DOCKAIR_POD_HOST"])
        let python = try executablePath("python3")
        let state = URL(fileURLWithPath: directory).appendingPathComponent("pods").appendingPathComponent(project)
        guard setenv("DOCKAIR_POD_DOCKAIR", executable.path, 1) == 0 else { throw POSIXError(.ENOMEM) }
        let command = ["-B", host, action, "--state-dir", state.path] + arguments
        if let payload {
            // A Compose environment may contain credentials. Only the helper's private stdin receives the plan.
            guard let file = tmpfile() else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { fclose(file) }
            let handle = FileHandle(fileDescriptor: fileno(file), closeOnDealloc: false)
            try handle.write(contentsOf: payload)
            try handle.seek(toOffset: 0)
            guard dup2(handle.fileDescriptor, STDIN_FILENO) >= 0 else { throw POSIXError(.EIO) }
            if handle.fileDescriptor != STDIN_FILENO { _ = fcntl(handle.fileDescriptor, F_SETFD, FD_CLOEXEC) }
            try replaceWithDocker(python, arguments: command)
        }
        try replaceWithDocker(python, arguments: command)
    }
}
