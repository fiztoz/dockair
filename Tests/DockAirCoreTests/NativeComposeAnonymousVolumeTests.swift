import Foundation
import Testing

@testable import DockAirCore

private let nativeComposeVolumeEnabled =
    ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
    && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_ENGINE"] == "1"

@Test(.enabled(if: nativeComposeVolumeEnabled))
func nativeDockAirComposeAnonymousWorkspaceVolume() async throws {
    try await verifyAnonymousWorkspaceVolume(nodePackage: false)
}

@Test(.enabled(if: nativeComposeVolumeEnabled))
func nativeDockAirComposeOfflineNodeDependencies() async throws {
    try await verifyAnonymousWorkspaceVolume(nodePackage: true)
}

private func verifyAnonymousWorkspaceVolume(nodePackage: Bool) async throws {
    let runtime = try await NativeRuntime()
    let image = nodePackage ? "node:22-alpine" : "alpine:3.22"
    _ = try await runtime.image(image)
    let before = try await capturePhase2Profile(runtime)
    let project = "deps-" + String(newID().prefix(12))
    let root = try temporaryDirectory()
    let workspace = root + "/checkout"
    let client = root + "/client"
    try privateDirectory(client + "/cli-plugins")
    try FileManager.default.createSymbolicLink(
        atPath: client + "/cli-plugins/docker-compose", withDestinationPath: try executablePath("docker-compose"))
    let file = URL(fileURLWithPath: root + "/compose.yaml")
    let hostModule = URL(fileURLWithPath: workspace + "/node_modules/host-only")
    if nodePackage {
        try privateDirectory(workspace + "/vendor/proof")
        let manifests: [(String, JSON)] = [
            (
                "package.json",
                [
                    "name": "anonymous-workspace", "private": true,
                    "dependencies": ["dockair-proof": "file:./vendor/proof"],
                ]
            ),
            ("vendor/proof/package.json", ["name": "dockair-proof", "version": "1.0.0", "main": "index.js"]),
        ]
        for (path, manifest) in manifests {
            try manifest.data().write(to: URL(fileURLWithPath: workspace + "/" + path))
        }
        try Data("module.exports = '\(project)'".utf8).write(
            to: URL(fileURLWithPath: workspace + "/vendor/proof/index.js"))
        try #require(!FileManager.default.fileExists(atPath: workspace + "/node_modules"))
    } else {
        try privateDirectory(workspace + "/node_modules")
        try Data(project.utf8).write(to: hostModule)
    }
    try Data(project.utf8).write(to: URL(fileURLWithPath: workspace + "/app.txt"))
    let socket = root + "/docker.sock"
    var env = ProcessInfo.processInfo.environment.filter {
        !["DOCKER_", "COMPOSE_", "DOCKAIR_"].contains(where: $0.key.hasPrefix)
    }
    env["DOCKER_HOST"] = "unix://" + socket
    env["DOCKER_CONFIG"] = client
    env["DOCKAIR_DEFAULT_NETWORK_ANCHOR"] = "0"
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? repo.appendingPathComponent("bin/dockair").path
    let dockair = ProcessRunner(binary: binary, environment: env)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: env)
    let endpoint = ["--data-dir", root + "/state", "--socket", socket]
    let compose = ["compose"] + endpoint + ["-p", project, "-f", file.path]
    let up = compose + ["up", "-d", "--wait"]
    let app = project + "-app-1"
    func write(revision: String) throws {
        let yaml = """
            services:
              app:
                image: \(image)
                pull_policy: never
                network_mode: none
                command: [sleep, '600']
                environment: {REVISION: '\(revision)'}
                volumes:
                  - ./checkout:/app
                  - /app/node_modules
            """
        try Data(yaml.utf8).write(to: file, options: .atomic)
    }
    func inspect() async throws -> JSON {
        let items = try JSON.decode(await docker.checked(["inspect", app])).array
        return try #require(items.first)
    }
    func moduleVolume(_ container: JSON) throws -> String {
        let mount = try #require(container["Mounts"].array.first { $0["Destination"] == "/app/node_modules" })
        try #require(mount["Type"] == "volume" && !mount["Name"].string.isEmpty)
        return mount["Name"].string
    }
    func loadPackage() async throws -> Data {
        try await docker.checked([
            "exec", "-w", "/app", app, "node", "-e",
            "if (require('fs').lstatSync('node_modules/dockair-proof').isSymbolicLink()) process.exit(1); process.stdout.write(require('dockair-proof'))",
        ])
    }
    do {
        try write(revision: "one")
        _ = try await dockair.checked(["start"] + endpoint)
        _ = try await dockair.checked(up, timeout: .seconds(90))
        let first = try await inspect()
        let volume = try moduleVolume(first)
        let volumeInfo = try #require(try JSON.decode(await docker.checked(["volume", "inspect", volume])).array.first)
        let disk = volumeInfo["Mountpoint"].string
        let expectedDisk = URL(fileURLWithPath: root + "/state/volumes/" + volume + "/data.ext4").standardizedFileURL
            .path
        try #require(volumeInfo["Labels"].object[anonymousVolumeLabel] != nil)
        try #require(URL(fileURLWithPath: disk).standardizedFileURL.path == expectedDisk)
        _ = try await docker.checked([
            "exec", app, "sh", "-ec",
            #"test "$(cat /app/app.txt)" = "$1"; test ! -e /app/node_modules/host-only; printf %s "$1" >/app/node_modules/guest-only"#,
            "--", project,
        ])
        let guestOnly = workspace + "/node_modules/guest-only"
        try #require(!FileManager.default.fileExists(atPath: guestOnly) && FileManager.default.fileExists(atPath: disk))
        if nodePackage {
            _ = try await docker.checked(
                [
                    "exec", "-w", "/app", app, "npm", "install", "--offline", "--ignore-scripts", "--no-audit",
                    "--no-fund", "--package-lock=false", "--install-links",
                ], timeout: .seconds(90))
            try #require(try await loadPackage() == Data(project.utf8))
            let marker = try await docker.run(["exec", app, "test", "-e", "/app/node_modules/guest-only"])
            try #require([0, 1].contains(marker.code))
            print("The extraneous file was \(marker.code == 0 ? "present" : "absent") immediately after npm install.")
        }
        _ = try await dockair.checked(up, timeout: .seconds(90))
        try #require(try await inspect()["Id"] == first["Id"])
        try write(revision: "two")
        _ = try await dockair.checked(up, timeout: .seconds(90))
        let second = try await inspect()
        try #require(second["Id"] != first["Id"] && (try moduleVolume(second)) == volume)
        _ = try await docker.checked([
            "exec", app, "sh", "-ec", #"test "$REVISION" = two; test ! -e /app/node_modules/host-only"#,
        ])
        if nodePackage {
            try #require(try await loadPackage() == Data(project.utf8))
        } else {
            try #require(
                try await docker.checked(["exec", app, "cat", "/app/node_modules/guest-only"]) == Data(project.utf8))
        }
        _ = try await dockair.checked(compose + ["down"], timeout: .seconds(90))
        try #require(FileManager.default.fileExists(atPath: disk))
        _ = try await dockair.checked(up, timeout: .seconds(90))
        let fresh = try await moduleVolume(inspect())
        try #require(fresh != volume)
        _ = try await docker.checked(["exec", app, "test", "!", "-e", "/app/node_modules/guest-only"])
        if nodePackage {
            _ = try await docker.checked(["exec", app, "test", "!", "-e", "/app/node_modules/dockair-proof"])
        }
        _ = try await dockair.checked(compose + ["down", "--volumes"], timeout: .seconds(90))
        let remaining = try await docker.checked(["volume", "ls", "-q"])
        try #require(
            String(decoding: remaining, as: UTF8.self).split(whereSeparator: \.isWhitespace) == [Substring(volume)])
        _ = try await docker.checked(["volume", "rm", volume])
        try #require(!FileManager.default.fileExists(atPath: disk))
        if nodePackage {
            let hostModules = workspace + "/node_modules"
            if FileManager.default.fileExists(atPath: hostModules) {
                try #require(try FileManager.default.contentsOfDirectory(atPath: hostModules).isEmpty)
                print("The Mac checkout retained an empty node_modules mountpoint.")
            } else {
                print("The Mac checkout still has no node_modules directory.")
            }
            try #require(!FileManager.default.fileExists(atPath: workspace + "/package-lock.json"))
        } else {
            try #require(try Data(contentsOf: hostModule) == Data(project.utf8))
        }
        try #require(!FileManager.default.fileExists(atPath: guestOnly))
        _ = try await dockair.checked(["stop"] + endpoint)
    } catch {
        if FileManager.default.fileExists(atPath: socket) {
            do { _ = try await dockair.checked(compose + ["down", "--volumes"], timeout: .seconds(90)) } catch {
                Issue.record("Anonymous workspace cleanup failed: \(error)")
            }
            _ = try? await dockair.checked(["stop"] + endpoint)
        }
        if try await capturePhase2Profile(runtime) == before { try FileManager.default.removeItem(atPath: root) }
        throw error
    }
    try #require(try await capturePhase2Profile(runtime) == before, "retained fixture \(root)")
    try FileManager.default.removeItem(atPath: root)
}
