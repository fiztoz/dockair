import ArgumentParser
import Foundation

@main
struct DockAirCloudCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "dockair-cloud",
        abstract: "Manage one Cloud Hypervisor VM over an explicit private Unix socket.",
        version: "0.1.0",
        subcommands: [Create.self, Boot.self, Status.self, Pause.self, Resume.self, Shutdown.self]
    )

    struct SocketOptions: ParsableArguments {
        @Option(
            name: .long,
            help: "Absolute path to the private Cloud Hypervisor API socket. Required; there is no default."
        )
        var socket: String
    }

    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Create a VM from an explicit VmConfig JSON file (PUT /api/v1/vm.create)."
        )

        @OptionGroup var socketOptions: SocketOptions

        @Option(
            name: .long,
            help: "Path to a JSON file containing a Cloud Hypervisor VmConfig. Required."
        )
        var config: String

        func run() async throws {
            try await CloudCLI.execute(.create, socket: socketOptions.socket, configPath: config)
        }
    }

    struct Boot: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Boot the created VM (PUT /api/v1/vm.boot)."
        )

        @OptionGroup var socketOptions: SocketOptions

        func run() async throws {
            try await CloudCLI.execute(.boot, socket: socketOptions.socket)
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the VM state from vm.info as JSON (GET /api/v1/vm.info)."
        )

        @OptionGroup var socketOptions: SocketOptions

        func run() async throws {
            try await CloudCLI.execute(.status, socket: socketOptions.socket)
        }
    }

    struct Pause: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Pause the running VM (PUT /api/v1/vm.pause)."
        )

        @OptionGroup var socketOptions: SocketOptions

        func run() async throws {
            try await CloudCLI.execute(.pause, socket: socketOptions.socket)
        }
    }

    struct Resume: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Resume the paused VM (PUT /api/v1/vm.resume)."
        )

        @OptionGroup var socketOptions: SocketOptions

        func run() async throws {
            try await CloudCLI.execute(.resume, socket: socketOptions.socket)
        }
    }

    struct Shutdown: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Ask the VM guest to shut down (PUT /api/v1/vm.shutdown); does not stop the VMM."
        )

        @OptionGroup var socketOptions: SocketOptions

        func run() async throws {
            try await CloudCLI.execute(.shutdown, socket: socketOptions.socket)
        }
    }
}

enum CloudCLI {
    static func execute(_ action: CloudAction, socket: String, configPath: String? = nil) async throws {
        do {
            let output = try await CloudSession(socketPath: socket).perform(action, configPath: configPath)
            if !output.isEmpty {
                FileHandle.standardOutput.write(Data((output + "\n").utf8))
            }
        } catch {
            try fail(error)
        }
    }

    static func fail(_ error: Error) throws -> Never {
        if let cloudError = error as? CloudError {
            FileHandle.standardError.write(Data((cloudError.description + "\n").utf8))
            throw ExitCode(cloudError.exitCode.rawValue)
        }
        let detail = CloudText.sanitize(String(describing: error), limit: 300)
        FileHandle.standardError.write(Data(("error: unexpected failure: \(detail). No retry was attempted.\n").utf8))
        throw ExitCode(1)
    }
}
