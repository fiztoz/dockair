import ArgumentParser
import DockAirCore
import Foundation

struct GatewayDNSOptions: ParsableArguments {
    @Option(help: "Serve Mac DNS for this .test domain on loopback, for example dockair.test.")
    var hostDNSDomain: String?
    @Option(help: "Loopback UDP and TCP port for --host-dns-domain. Defaults to 10553.")
    var hostDNSPort: Int?

    func settings() throws -> (domain: String?, port: Int) {
        if hostDNSPort != nil && hostDNSDomain == nil {
            throw ValidationError("--host-dns-port requires --host-dns-domain")
        }
        let port = hostDNSPort ?? 10553
        guard (0...65535).contains(port) else { throw ValidationError("DNS port must be between 0 and 65535") }
        return (try hostDNSDomain.map(hostDNSZone), port)
    }
}

struct HostDNS: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "host-dns", abstract: "Resolve Compose services and Docker container names on this Mac.")
    enum Action: String, ExpressibleByArgument { case serve, install, remove, status }
    @Argument(help: "Serve DNS, install or remove the macOS split resolver, or show its installed status.")
    var action: Action
    @OptionGroup var options: CommonOptions
    @Option(help: "Local .test domain used for Docker and Compose names.") var domain = "dockair.test"
    @Option(help: "Loopback DNS port for both UDP and TCP.") var port = 10553

    mutating func run() async throws {
        let zone = try hostDNSZone(domain)
        let port = self.port
        switch action {
        case .install, .remove, .status:
            let operation: HostDNSResolverAction = action == .install ? .install : action == .remove ? .remove : .status
            let installed = try configureHostDNSResolver(operation, zone: zone, port: port)
            print(
                installed
                    ? "macOS resolver for \(zone) uses 127.0.0.1:\(port)." : "macOS resolver for \(zone) is absent.")
        case .serve:
            let socket = options.socketPath
            let lookup: @Sendable (String, String) async throws -> [String] = { service, project in
                let result = try await requestDaemon(
                    socket: socket, path: "/dockair/host-dns?service=\(service)&project=\(project)", timeoutSeconds: 3)
                guard result.status == 200 else {
                    throw ValidationError("host DNS lookup failed on the DockAir gateway")
                }
                return try JSONDecoder().decode([String].self, from: result.body)
            }
            // Check the selected gateway supports host DNS before reporting readiness.
            _ = try await lookup("dockair-readiness", "")
            let server = try await HostDNSServer.start(zone: zone, port: port, lookup: lookup)
            let signals = terminationSignals { Task { await server.stop() } }
            defer { for signal in signals { signal.cancel() } }
            FileHandle.standardError.write(Data("Host DNS ready: 127.0.0.1:\(server.port) (\(zone))\n".utf8))
            do { try await server.wait() } catch {
                await server.stop()
                throw error
            }
            await server.stop()
        }
    }
}
