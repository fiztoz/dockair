import ArgumentParser
import DockAirCore
import Foundation

struct UserSocket: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "user-socket", abstract: "Install or remove the DockAir link at ~/.docker/run/docker.sock.")
    enum Action: String, ExpressibleByArgument { case install, remove }
    @OptionGroup var options: CommonOptions
    @Argument(help: "Install the link to a running DockAir gateway, or remove its registered link.") var action: Action

    mutating func run() async throws {
        let path = try await configureDockerUserSocket(
            socket: options.socketPath, home: FileManager.default.homeDirectoryForCurrentUser,
            install: action == .install)
        print(action == .install ? "DockAir user socket: \(path)" : "DockAir user socket removed: \(path)")
    }
}

struct SystemSocket: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "system-socket", abstract: "Install or remove the DockAir link at /var/run/docker.sock.")
    @Argument(help: "Install a link to a running gateway, or remove the matching registered link.")
    var action: UserSocket.Action
    @Option(help: "Absolute socket path of the user's DockAir gateway.") var socket: String

    mutating func run() async throws {
        _ = try await configureDockerSystemSocket(socket: socket, install: action == .install)
        print(action == .install ? "DockAir system socket: /var/run/docker.sock" : "DockAir system socket removed.")
    }
}
