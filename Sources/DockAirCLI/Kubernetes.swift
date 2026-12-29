import ArgumentParser
import Darwin
import DockAirCore
import Foundation

struct KubernetesCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "k8s", abstract: "Manage Apple Kubernetes clusters owned by this DockAir directory.",
        subcommands: [
            Create.self, List.self, Status.self, Kubeconfig.self, Start.self, Load.self, Forward.self,
            LoadBalancer.self, Delete.self, IsolatedRun.self, IsolatedLogs.self, IsolatedExec.self,
            IsolatedForward.self, IsolatedClean.self, IsolatedVolume.self, Doctor.self,
        ])

    struct Options: ParsableArguments {
        @Option(name: .long, help: "State directory. Defaults to DOCKAIR_HOME or ~/.dockair.")
        var dataDir: String?
        @Option(name: .long, help: "Apple Container executable. Defaults to DOCKAIR_CONTAINER or container.")
        var containerBin: String?

        func execute(_ action: Kubernetes.Action, interrupted notice: String? = nil) async throws {
            let output = try await untilSignal(notice) { try await $0.run(action) }
            print(output)
        }

        /// A signal cancels the operation, which then finishes or undoes what it started. Closing the
        /// terminal counts too, unless the command runs under nohup.
        func untilSignal<T: Sendable>(
            _ notice: String?, _ operation: @escaping @Sendable (Kubernetes) async throws -> T
        ) async throws -> T {
            let clusters = Kubernetes(directory: dockAirDirectory(dataDir), binary: containerBin)
            let task = Task { try await operation(clusters) }
            var hangup = sigaction()
            sigaction(SIGHUP, nil, &hangup)
            let ignored = unsafeBitCast(hangup.__sigaction_u.__sa_handler, to: Int.self) == 1
            let sources = terminationSignals(ignored ? [SIGINT, SIGTERM] : [SIGINT, SIGTERM, SIGHUP]) {
                if let notice { try? FileHandle.standardError.write(contentsOf: Data((notice + "\n").utf8)) }
                task.cancel()
            }
            defer { for source in sources { source.cancel() } }
            do { return try await task.value } catch is CancellationError { throw ExitCode(130) }
        }
    }

    struct Doctor: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Check a cluster's health without changing it; --repair runs the guarded start recovery.")
        @OptionGroup var options: Options
        @Argument(help: "Local cluster name.") var name: String
        @Flag(name: .long, help: "Repair by running the guarded start recovery.") var repair = false

        func run() async throws {
            try await options.execute(
                .doctor(name, repair: repair),
                interrupted: repair
                    ? "Interrupted. \(name) keeps starting; run dockair k8s doctor \(name) --repair again to wait for it."
                    : "Interrupted.")
        }
    }

    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Create a cluster with a private kubeconfig. May download images. Host image sharing stays off.")
        @OptionGroup var options: Options
        @Option(help: "Local cluster name (lowercase letters, digits and internal hyphens).") var name: String
        @Option(help: "Virtual CPUs for the control plane (minimum 2).") var cpus: Int64 = 2
        @Option(help: "Control-plane memory, e.g. 3g or 4096m (minimum 2 GiB).") var memory: String = "3g"
        @Option(help: "Dedicated workers: 0 or 1. The worker adds 2 CPUs and 2 GiB.")
        var workers: Int = 0

        func run() async throws {
            try await options.execute(
                .create(name, cpus: cpus, memory: memory, workers: workers),
                interrupted: "Interrupted. Waiting for Apple's create to finish, then deleting \(name).")
        }
    }

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List clusters recorded by this DockAir directory.")
        @OptionGroup var options: Options
        func run() async throws { try await options.execute(.list) }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show the native cluster state and kubeconfig availability.")
        @OptionGroup var options: Options
        @Argument var name: String
        func run() async throws { try await options.execute(.status(name)) }
    }

    struct Kubeconfig: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the private kubeconfig path, not its contents.")
        @OptionGroup var options: Options
        @Argument var name: String
        func run() async throws { try await options.execute(.kubeconfig(name)) }
    }

    struct Start: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Restart a stopped cluster or recover its stopped worker, then wait for API and DNS.")
        @OptionGroup var options: Options
        @Argument var name: String
        func run() async throws {
            try await options.execute(
                .start(name),
                interrupted: "Interrupted. \(name) keeps starting; run dockair k8s start \(name) again to wait for it.")
        }
    }

    struct Load: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Copy local Docker images into the cluster, so pods can run them without a registry.")
        @OptionGroup var options: Options
        @Argument(help: "Local cluster name.") var name: String
        @Argument(help: "Images by name and tag, as docker images lists them.") var images: [String]

        func run() async throws {
            print(try await options.untilSignal(nil) { try await $0.load(name, images: images) })
        }
    }

    struct IsolatedRun: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "isolated-run", abstract: "Run a one-shot Pod in a separate offline VM (experimental).")
        @OptionGroup var options: Options
        @Option(help: "Named Apple disk mounted at /data in the job VM. No host paths are accepted.")
        var volume: String?
        @Argument var cluster: String
        @Argument var pod: String
        @Argument var image: String
        @Argument(
            parsing: .captureForPassthrough, help: "Absolute guest executable and arguments. Visible in the Pod spec.")
        var command: [String]

        func run() async throws {
            let code = try await options.untilSignal("Stopping the isolated job…") {
                try await $0.isolatedRun(cluster, pod: pod, image: image, command: command, volume: volume)
            }
            if code != 0 { throw ExitCode(code) }
        }
    }

    struct IsolatedLogs: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "isolated-logs",
            abstract: "Read combined stdout and stderr from a running isolated job VM.")
        @OptionGroup var options: Options
        @Argument var cluster: String
        @Argument var pod: String
        @Option(help: "Show only the last N lines.") var tail: Int?
        @Flag(name: .shortAndLong, help: "Follow until the job ends or you interrupt the reader.") var follow = false

        func run() async throws {
            try await options.untilSignal(nil) {
                try await $0.isolatedLogs(cluster, pod: pod, tail: tail, follow: follow) { data in
                    try FileHandle.standardOutput.write(contentsOf: data)
                }
            }
        }
    }

    struct IsolatedExec: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "isolated-exec",
            abstract: "Run a command in a running isolated job VM; no TTY is allocated (experimental).")
        @OptionGroup var options: Options
        @Argument var cluster: String
        @Argument var pod: String
        @Flag(name: .shortAndLong, help: "Attach standard input to the command.") var interactive = false
        @Argument(
            parsing: .captureForPassthrough, help: "Absolute guest executable and arguments.")
        var command: [String]

        func run() async throws {
            let code = try await options.untilSignal(nil) {
                try await $0.isolatedExec(
                    cluster, pod: pod, command: command,
                    stdin: interactive ? .standardInput : nil,
                    stdout: .standardOutput, stderr: .standardError)
            }
            if code != 0 { throw ExitCode(code) }
        }
    }

    struct IsolatedForward: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "isolated-forward",
            abstract: "Forward one TCP loopback connection at a time to an isolated VM (experimental).",
            discussion: "Requires /usr/local/bin/python3 in the guest. Other local processes can connect.")
        @OptionGroup var options: Options
        @Argument var cluster: String
        @Argument var pod: String
        @Argument(help: "HOST:PORT, PORT for the same port on both sides, or :PORT for a free port.") var ports: String

        func run() async throws {
            try await options.untilSignal(nil) { clusters in
                try await clusters.isolatedForward(cluster, pod: pod, ports: ports) { port in
                    print("Forwarding \(port)")
                    fflush(stdout)
                }
            }
        }
    }

    struct IsolatedClean: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "isolated-clean", abstract: "Reap the owned VM after an interrupted isolated-run.")
        @OptionGroup var options: Options
        @Argument var cluster: String
        func run() async throws {
            try await options.untilSignal(nil) { try await $0.cleanIsolated(cluster) }
        }
    }

    struct IsolatedVolume: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "isolated-volume",
            abstract: "Manage named Apple disks mounted at /data in isolated VMs (experimental).",
            discussion: "No host paths. Deleting a volume permanently destroys its data.",
            subcommands: [Create.self, List.self, Delete.self])

        struct Create: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Create a named Apple disk for isolated jobs at /data. No host paths are exposed.")
            @OptionGroup var options: Options
            @Argument(help: "Local cluster name.") var cluster: String
            @Argument(help: "Volume name.") var name: String

            func run() async throws {
                let result = try await options.untilSignal(nil) {
                    try await $0.isolatedVolume(cluster, action: .create(name))
                }
                print(result)
            }
        }

        struct List: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "List isolated volumes for a cluster.")
            @OptionGroup var options: Options
            @Argument(help: "Local cluster name.") var cluster: String

            func run() async throws {
                print(try await options.untilSignal(nil) { try await $0.isolatedVolume(cluster, action: .list) })
            }
        }

        struct Delete: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Delete a named isolated volume. Permanently destroys its data.")
            @OptionGroup var options: Options
            @Argument(help: "Local cluster name.") var cluster: String
            @Argument(help: "Volume name.") var name: String

            func run() async throws {
                let result = try await options.untilSignal(nil) {
                    try await $0.isolatedVolume(cluster, action: .delete(name))
                }
                print(result)
            }
        }
    }

    struct Forward: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Open a Service on 127.0.0.1 until interrupted or until the cluster is deleted.")
        @OptionGroup var options: Options
        @Argument(help: "Local cluster name.") var name: String
        @Argument(help: "Kubernetes Service with a TCP port.") var service: String
        @Argument(help: "HOST:PORT, PORT for the same port on both sides, or :PORT for a free port.") var ports: String
        @Option(name: .shortAndLong, help: "Kubernetes namespace of the Service.") var namespace = "default"

        func run() async throws {
            let request = try KubernetesForward(service: service, namespace: namespace, ports: ports)
            // Each connection takes two descriptors and macOS starts shells at 256.
            var limit = rlimit()
            if getrlimit(RLIMIT_NOFILE, &limit) == 0, limit.rlim_cur < 4096 {
                limit.rlim_cur = min(limit.rlim_max, 4096)
                setrlimit(RLIMIT_NOFILE, &limit)
            }
            try await options.untilSignal(nil) { clusters in
                try await clusters.forward(name, request) { port in
                    print("Forwarding \(port)")
                    fflush(stdout)
                }
            }
        }
    }

    struct LoadBalancer: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "load-balancer",
            abstract: "Open a TCP LoadBalancer Service on 127.0.0.1 using its existing NodePorts.")
        @OptionGroup var options: Options
        @Argument(help: "Local cluster name.") var name: String
        @Argument(help: "Kubernetes LoadBalancer Service.") var service: String
        @Option(name: .shortAndLong, help: "Kubernetes namespace of the Service.") var namespace = "default"
        @Flag(name: .long, help: "Pick free host ports instead of matching Service ports (1024 and up).")
        var ephemeral = false

        func run() async throws {
            try await options.untilSignal(nil) { clusters in
                try await clusters.loadBalancer(
                    name, service: service, namespace: namespace, ephemeral: ephemeral
                ) { ports in
                    for port in ports {
                        print("Forwarding \(port)")
                        fflush(stdout)
                    }
                }
            }
        }
    }

    struct Delete: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Delete a verified cluster, its workloads and its kubeconfig.")
        @OptionGroup var options: Options
        @Argument var name: String
        func run() async throws { try await options.execute(.delete(name)) }
    }
}
