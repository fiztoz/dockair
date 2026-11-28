import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_RECREATE"] == "1"))
func nativeDockAirComposeImageOnlyConfigRecreation() async throws {
    let runtime = try await NativeRuntime()
    let image = "python:3.12-alpine"
    _ = try await runtime.image(image)
    let baseline = try await capturePhase2Profile(runtime)
    let project = "recreate-" + String(newID().prefix(12))
    let data = try temporaryDirectory()
    let file = URL(fileURLWithPath: data + "/compose.json")
    let client = data + "/client"
    try privateDirectory(client + "/cli-plugins")
    try FileManager.default.createSymbolicLink(
        atPath: client + "/cli-plugins/docker-compose", withDestinationPath: try executablePath("docker-compose"))
    let store = try Store(directory: data + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let port = try availablePort()
    let address = "http://127.0.0.1:\(port)/"
    let server = try await GatewayServer.start(gateway: gateway, socket: data + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter {
        !["DOCKER_", "COMPOSE_", "DOCKAIR_"].contains(where: $0.key.hasPrefix)
    }
    environment["DOCKER_CONFIG"] = client
    environment["DOCKER_HOST"] = "unix://" + server.socket
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    let dockair = ProcessRunner(binary: binary, environment: environment)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let compose = ["compose", "--socket", server.socket, "-f", file.path, "-p", project]
    let up = compose + ["up", "-d", "--wait"]
    let app = project + "-app-1"
    let sibling = project + "-keeper-1"

    func write(_ revision: String, using selected: String) throws {
        let config: JSON = [
            "services": [
                "keeper": [
                    "image": .string(image), "pull_policy": "never", "network_mode": "none",
                    "command": ["sleep", "600"], "volumes": ["shared:/shared"],
                ],
                "app": [
                    "image": .string(selected), "pull_policy": "never", "network_mode": "bridge",
                    "environment": ["REVISION": .string(revision)], "ports": [.string("127.0.0.1:\(port):8080")],
                    "volumes": ["shared:/shared:ro"], "depends_on": ["keeper"],
                    // Compose's serialized config escapes the dollar so the guest shell expands REVISION.
                    "command": [
                        "sh", "-ec",
                        .string(
                            "mkdir -p /tmp/www; printf %s \"$$REVISION\" >/tmp/www/index.html; "
                                + "exec python3 -m http.server 8080 --directory /tmp/www"
                        ),
                    ],
                    "healthcheck": [
                        "test": ["CMD", "wget", "-qO", "/dev/null", "http://127.0.0.1:8080/"],
                        "interval": "1s", "timeout": "2s", "retries": 15,
                    ],
                ],
            ],
            "volumes": ["shared": [:]],
        ]
        try config.data().write(to: file, options: .atomic)
    }

    func check(_ revision: String) async throws -> String {
        let appState = try store.container(app)
        let result = await gateway.handle(try Request(method: "GET", uri: "/containers/\(app)/json"))
        let inspect = try JSON.decode(result.body)
        try #require(inspect["State"]["Health"]["Status"].string == "healthy")
        let binding = try #require(inspect["NetworkSettings"]["Ports"]["8080/tcp"].array.first)
        try #require(binding["HostIp"].string == "127.0.0.1" && binding["HostPort"].string == String(port))
        let body = try await ProcessRunner(binary: "/usr/bin/curl").checked([
            "--fail", "--silent", "--show-error", "--noproxy", "*", "--max-time", "8", address,
        ])
        try #require(String(decoding: body, as: UTF8.self) == revision)
        try #require(try await docker.checked(["exec", app, "cat", "/shared/proof"]) == Data(project.utf8))
        return appState.id
    }
    do {
        try write("first", using: image)
        _ = try await dockair.checked(up, timeout: .seconds(90))
        _ = try await docker.checked(["exec", sibling, "sh", "-ec", "printf %s \"$1\" >/shared/proof", "--", project])
        let original = try await check("first")
        let siblingID = try store.container(sibling).id
        let before = store.snapshot()
        let missing = "dockair.invalid/\(project):missing"
        try write("second", using: missing)
        let failure = try await dockair.run(up, timeout: .seconds(60))
        let detail = String(decoding: failure.stdout + failure.stderr, as: UTF8.self)
        try #require(failure.code != 0 && detail.contains(missing), "\(detail)")
        try #require(try await check("first") == original)
        try #require(Set(store.snapshot().containers.keys) == Set(before.containers.keys))
        try write("second", using: image)
        _ = try await dockair.checked(up, timeout: .seconds(90))
        let replacement = try await check("second")
        try #require(replacement != original && (try store.container(sibling)).id == siblingID)
        try #require(store.snapshot().volumes == before.volumes)
        _ = try await dockair.checked(up, timeout: .seconds(90))
        try #require(try await check("second") == replacement)
        try #require(Set(store.snapshot().containers.keys) == [replacement, siblingID])
        print("Image-only \(app) served first then second at \(address); \(original) -> \(replacement).")
        print("Missing replacement kept original HTTP and volume data. Keeper \(siblingID) survived both updates.")
        _ = try await dockair.checked(compose + ["down", "--volumes"], timeout: .seconds(90))
        let after = store.snapshot()
        try #require(after.containers.isEmpty && after.volumes.isEmpty && after.networks.isEmpty)
    } catch {
        do {
            try write("second", using: image)
            _ = try await dockair.checked(compose + ["down", "--volumes"], timeout: .seconds(90))
        } catch { Issue.record("Compose recreation cleanup failed: \(error)") }
        await server.stop()
        if try await capturePhase2Profile(runtime) == baseline {
            try FileManager.default.removeItem(atPath: data)
        } else {
            Issue.record("Retained Compose recreation fixture \(data); native state differs")
        }
        throw error
    }
    await server.stop()
    try #require(try await capturePhase2Profile(runtime) == baseline, "retained Compose recreation fixture \(data)")
    try FileManager.default.removeItem(atPath: data)
}
