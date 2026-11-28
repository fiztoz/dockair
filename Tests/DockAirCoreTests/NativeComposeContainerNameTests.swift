import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_CONTAINER_NAME"] == "1"))
func nativeDockAirComposeContainerName() async throws {
    let runtime = try await NativeRuntime()
    for image in ["python:3.12-alpine", serviceDNSImage] { _ = try await runtime.image(image) }
    let baseline = try await capturePhase2Profile(runtime)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let directory = try temporaryDirectory()
    let project = "names-" + String(newID().prefix(12))
    let custom = project + "-endpoint"
    let peer = project + "-peer-1"
    let file = URL(fileURLWithPath: directory + "/compose.yaml")
    func writeProject(revision: String) throws {
        let yaml = """
            services:
              backend:
                container_name: \(custom)
                image: python:3.12-alpine
                pull_policy: never
                command: ["sleep", "600"]
                environment:
                  REVISION: "\(revision)"
              peer:
                image: python:3.12-alpine
                pull_policy: never
                command: ["sleep", "600"]
                depends_on: [backend]
            """
        try Data(yaml.utf8).write(to: file)
    }
    try writeProject(revision: "one")
    let config = directory + "/client"
    try privateDirectory(config + "/cli-plugins")
    try FileManager.default.createSymbolicLink(
        atPath: config + "/cli-plugins/docker-compose", withDestinationPath: try executablePath("docker-compose"))
    let socket = directory + "/docker.sock"
    var environment = ProcessInfo.processInfo.environment.filter {
        !["DOCKER_", "COMPOSE_", "DOCKAIR_"].contains(where: $0.key.hasPrefix)
    }
    environment["DOCKER_CONFIG"] = config
    environment["DOCKER_HOST"] = "unix://" + socket
    // This fixture uses only its project bridge.
    environment["DOCKAIR_DEFAULT_NETWORK_ANCHOR"] = "0"
    let cli = ProcessRunner(binary: binary, environment: environment)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let compose = ["compose", "--socket", socket, "-p", project, "-f", file.path]
    let state = directory + "/state"
    let endpoint = ["--socket", socket, "--data-dir", state]
    _ = try await cli.checked(["start"] + endpoint)

    func inspectAndResolve(revision: String) async throws -> [String] {
        let output = try await docker.checked(["container", "inspect", custom, peer])
        let inspected = try JSON.decode(output).array
        try #require(inspected.map { $0["Name"].string } == ["/" + custom, "/" + peer])
        let services = inspected.map { $0["Config"]["Labels"]["com.dockair.compose.service"].string }
        try #require(services == ["backend", "peer"])
        try #require(inspected[0]["Config"]["Env"].strings.contains("REVISION=\(revision)"))
        try #require(inspected.allSatisfy { $0["State"]["Running"].bool })
        let ids = inspected.map { $0["Id"].string }
        let all = try await docker.checked(["ps", "--no-trunc", "-aq"])
        try #require(Set(ids) == Set(String(decoding: all, as: UTF8.self).split(separator: "\n").map(String.init)))
        try #require(Set(ids).count == 2)
        let network = inspected[0]["NetworkSettings"]["Networks"][project + "_default"]
        let address = network["IPAddress"].string
        try #require(!address.isEmpty && network["Aliases"].strings.contains("backend"))
        // Query through the peer's normal guest resolver. Give CoreDNS time to reload its hosts file.
        let resolve = """
            import socket, sys, time
            until = time.monotonic() + 10
            while True:
                try:
                    addresses = [socket.gethostbyname(name) for name in sys.argv[2:]]
                    if addresses == [sys.argv[1], sys.argv[1]]:
                        print(*addresses)
                        break
                except socket.gaierror:
                    pass
                if time.monotonic() >= until:
                    sys.exit("guest DNS did not converge for " + str(sys.argv[2:]))
                time.sleep(0.25)
            """
        let addresses = try await docker.checked(["exec", peer, "python3", "-c", resolve, address, "backend", custom])
        try #require(String(decoding: addresses, as: UTF8.self) == "\(address) \(address)\n")
        print("Peer \(peer) resolved service backend and container \(custom) to \(address).")
        return ids
    }
    do {
        let up = compose + ["up", "-d", "--wait"]
        _ = try await cli.checked(up, timeout: .seconds(120))
        let original = try await inspectAndResolve(revision: "one")
        _ = try await cli.checked(up, timeout: .seconds(120))
        try #require(try await inspectAndResolve(revision: "one") == original)
        print("Repeated up preserved both container IDs: \(original.joined(separator: ", ")).")
        try writeProject(revision: "two")
        _ = try await cli.checked(up, timeout: .seconds(120))
        let replacement = try await inspectAndResolve(revision: "two")
        try #require(replacement[0] != original[0] && replacement[1] == original[1])
        print("Recreation preserved the custom name and the peer's original container ID.")
        _ = try await cli.checked(compose + ["down"], timeout: .seconds(90))
    } catch {
        do { _ = try await cli.checked(compose + ["down"], timeout: .seconds(90)) } catch {
            Issue.record("Compose container_name cleanup failed: \(error)")
        }
        _ = try await cli.checked(["stop"] + endpoint)
        if try await capturePhase2Profile(runtime) == baseline {
            try FileManager.default.removeItem(atPath: directory)
        } else {
            Issue.record("Native inventory differs; retained fixture \(directory)")
        }
        throw error
    }
    _ = try await cli.checked(["stop"] + endpoint)
    let after = try Store(directory: state).snapshot()
    try #require(after.containers.isEmpty && after.networks.isEmpty && after.volumes.isEmpty)
    try #require(try await capturePhase2Profile(runtime) == baseline, "Retained fixture \(directory)")
    try FileManager.default.removeItem(atPath: directory)
}
