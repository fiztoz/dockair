import Foundation
import Testing

@testable import DockAirCore

private let nativeOnBuildEnabled =
    ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
    && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILD"] == "1"
    && ProcessInfo.processInfo.environment["DOCKAIR_TEST_ONBUILD"] == "1"

let nativeOnBuildOwnerLabel = "com.dockair.tests.onbuild"
func nativeOnBuildContainerName(_ token: String) -> String { "dockair-onbuild-" + token.prefix(32) }

/// Opt-in only: borrows the running builder, never starts/stops it or collects its cache.
@Test(.enabled(if: nativeOnBuildEnabled))
func nativeCommitOnBuildOrderedOnce() async throws {
    let runtime = try await NativeRuntime()
    // All runtime preconditions are read-only, before even creating the private root.
    try await checkBuildKit(runtime)
    for reference in try await runtime.infrastructureImages().union(["alpine:3.22"]) {
        _ = try await runtime.image(reference)
    }
    let dockerPath = try executablePath("docker")
    let buildxPath = try executablePath("docker-buildx")
    let baseline = try await capturePhase2Profile(runtime)
    let token = newID().lowercased()
    let label = nativeOnBuildOwnerLabel
    let source = nativeOnBuildContainerName(token)
    let child = source + "-child"
    try checkName(source)
    try checkName(child)
    let parentTag = "dockair.invalid/onbuild-" + token + ":parent"
    let childTag = "dockair.invalid/onbuild-" + token + ":child"
    let references = try [parentTag, childTag].map { try runtime.normalizeImageReference($0) }
    for reference in references {
        guard !baseline.images.contains(where: { $0.hasPrefix(reference + "|") }) else {
            throw APIError(500, "ONBUILD test reference already exists")
        }
    }
    let directory = URL(fileURLWithPath: try temporaryDirectory()).resolvingSymlinksInPath().path
    try privateDirectory(directory)
    var server: GatewayServer?
    var store: Store?
    var originalFailure: String?
    var cleanupFailures: [String] = []
    let triggers = ["RUN printf A >> /onbuild-marker", "RUN printf B >> /onbuild-marker"]

    func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw APIError(500, message) }
    }
    func call(_ runner: ProcessRunner, _ arguments: [String], seconds: Int64 = 60) async throws -> Data {
        let result = try await runner.run(arguments, timeout: .seconds(seconds))
        // Keep stdout and stderr separately, so exact marker assertions cannot hide diagnostics.
        try result.stdout.write(to: URL(fileURLWithPath: directory + "/last-stdout"))
        try result.stderr.write(to: URL(fileURLWithPath: directory + "/last-stderr"))
        guard result.code == 0 else {
            throw APIError(
                500,
                "ONBUILD docker command failed (exit \(result.code)): \(arguments.joined(separator: " ")): \(String(decoding: result.stderr, as: UTF8.self))"
            )
        }
        return result.stdout
    }
    do {
        try JSONEncoder().encode(baseline).write(to: URL(fileURLWithPath: directory + "/baseline.json"))
        let privateStore = try Store(directory: directory + "/state")
        store = privateStore
        let privateServer = try await GatewayServer.start(
            gateway: Gateway(store: privateStore, runtime: runtime), socket: directory + "/docker.sock")
        server = privateServer
        var environment = ProcessInfo.processInfo.environment.filter { entry in
            !["DOCKER", "COMPOSE", "BUILDX", "DOCKAIR", "BUILDKIT"].contains {
                entry.key == $0 || entry.key.hasPrefix($0 + "_")
            }
        }
        let config = directory + "/docker-config"
        try privateDirectory(config)
        try privateDirectory(config + "/cli-plugins")
        try FileManager.default.createSymbolicLink(
            atPath: config + "/cli-plugins/docker-buildx", withDestinationPath: buildxPath)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: config + "/config.json"))
        environment["DOCKER_CONFIG"] = config
        environment["DOCKER_HOST"] = "unix://" + privateServer.socket
        environment["DOCKER_BUILDKIT"] = "1"
        environment["BUILDX_BUILDER"] = "default"
        let runner = ProcessRunner(binary: dockerPath, environment: environment)
        // No --bootstrap: this must only inspect the existing Docker driver.
        let driver = try await call(runner, ["buildx", "inspect", "default"])
        let driverRows = String(decoding: driver, as: UTF8.self).split(separator: "\n")
            .map { $0.split(whereSeparator: { $0.isWhitespace }).map(String.init) }
            .filter { $0.first == "Driver:" }
        try require(driverRows == [["Driver:", "docker"]], "ONBUILD acceptance requires the default Docker driver")
        _ = try await call(
            runner,
            [
                "run", "--pull=never", "--name", source, "--label", label + "=" + token,
                "--network", "none", "--cpus", "1", "--memory", "256m", "alpine:3.22",
                "sh", "-c", "printf seed > /committed-seed; test ! -e /onbuild-marker",
            ])
        _ = try await call(
            runner,
            [
                "commit", "--change", "LABEL " + label + "=" + token,
                "--change", "ONBUILD " + triggers[0], "--change", "ONBUILD " + triggers[1],
                source, parentTag,
            ], seconds: 180)
        let parentInspect = try JSONDecoder().decode(
            JSON.self, from: await call(runner, ["image", "inspect", parentTag]))
        try require(
            parentInspect.array.first?["Config"]["OnBuild"].array.map(\.string) == triggers,
            "commit did not retain the exact ordered ONBUILD instructions")
        let context = directory + "/context"
        try privateDirectory(context)
        // No syntax directive, remote context, package install or registry output.
        try Data(
            """
            FROM \(parentTag)
            LABEL \(label)=\(token)
            RUN test "$(cat /committed-seed)" = seed && test "$(cat /onbuild-marker)" = AB
            CMD ["cat", "/onbuild-marker"]
            """.utf8
        ).write(to: URL(fileURLWithPath: context + "/Dockerfile"))
        _ = try await call(
            runner,
            [
                "buildx", "build", "--builder", "default", "--pull=false", "--network", "none",
                "--provenance=false", "--progress", "plain", "--load", "--tag", childTag, context,
            ], seconds: 240)
        let childInspect = try JSONDecoder().decode(
            JSON.self, from: await call(runner, ["image", "inspect", childTag]))
        guard let config = childInspect.array.first?["Config"] else {
            throw APIError(500, "child image inspect is empty")
        }
        try require(
            config["OnBuild"] == .null || config["OnBuild"] == .array([]),
            "child image still carries consumed ONBUILD triggers")
        let marker = try await call(
            runner,
            [
                "run", "--pull=never", "--name", child, "--label", label + "=" + token,
                "--network", "none", "--cpus", "1", "--memory", "256m", childTag,
            ])
        try require(marker == Data("AB".utf8), "ONBUILD triggers did not execute in order exactly once")
    } catch {
        originalFailure = String(describing: error)
    }

    // Stop and drain before native fallback cleanup, including after Buildx
    // timeouts. If shutdown hangs/fails, no cleanup mutation is authorized.
    try await withNativeFixtureCleanupBarrier(
        stop: {
            if let server { await server.stop() }
        },
        cleanup: {
            // Cleanup runs after every partial setup/failure. Only private-store records with
            // our exact name and label may authorize deletion; never sweep native resources.
            if let store {
                for record in store.snapshot().containers.values {
                    do {
                        try require(
                            [source, child].contains(record.name) && record.config["Labels"][label].string == token,
                            "refusing cleanup of a container without exact test ownership")
                        // A gateway failure does not authorize a name-only native delete.
                        let natives = try await runtime.containers()
                        if let native = natives.first(where: { $0["configuration"]["id"].string == record.runtimeName })
                        {
                            try require(
                                native["configuration"]["id"].string == record.runtimeName
                                    && !baseline.containers.keys.contains(record.runtimeName)
                                    && native["configuration"]["labels"]["io.dockair.id"].string == record.id
                                    && native["configuration"]["labels"][label].string == token,
                                "refusing fallback deletion without exact native test ownership")
                            try await runtime.delete(record.runtimeName, force: true)
                        }
                    } catch { cleanupFailures.append("container cleanup: \(error)") }
                }
            }
            // Untag exact store keys WITHOUT garbage collection. Never delete by digest or
            // call deleteImage/rmi (which can invoke native shared-store GC).
            for reference in references.reversed() {
                do {
                    let inventory = try await runtime.images()
                    guard inventory.contains(where: { $0["buildReference"].string == reference }) else { continue }
                    let image = try await runtime.image(reference)
                    let variants = image["variants"].array
                    try require(
                        !variants.isEmpty
                            && variants.allSatisfy {
                                $0["config"]["config"]["Labels"][label].string == token
                            }, "refusing to untag an image without the unique test label")
                    try await runtime.untagImage(reference)
                } catch { cleanupFailures.append("image cleanup: \(error)") }
            }
        })
    do {
        let after = try await capturePhase2Profile(runtime)
        try JSONEncoder().encode(after).write(to: URL(fileURLWithPath: directory + "/after.json"))
        try require(after == baseline, "native SDK inventory differs from baseline after ONBUILD cleanup")
    } catch { cleanupFailures.append("inventory verification: \(error)") }
    if originalFailure == nil && cleanupFailures.isEmpty {
        do { try FileManager.default.removeItem(atPath: directory) } catch {
            cleanupFailures.append("private root cleanup: \(error)")
        }
    }
    if originalFailure != nil || !cleanupFailures.isEmpty {
        let report =
            ([originalFailure.map { "original: " + $0 }].compactMap { $0 }
            + cleanupFailures).joined(separator: "\n")
        // Retain context, private state, command output and both inventories on failure.
        do { try Data(report.utf8).write(to: URL(fileURLWithPath: directory + "/failure.txt")) } catch {
            cleanupFailures.append("failure evidence write: \(error)")
        }
        throw APIError(
            500,
            report + "\nEvidence retained: " + directory
                + (cleanupFailures.count > 0 ? "\nCleanup details: " + cleanupFailures.joined(separator: "; ") : ""))
    }
}
