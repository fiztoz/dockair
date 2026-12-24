import Foundation
import Testing

@testable import DockAirCore

/// Runs examples/testcontainers-java (Testcontainers for Java 2.0) against a private gateway with
/// its defaults, including privileged Ryuk, then waits for Ryuk to remove what the session created.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_TESTCONTAINERS"] == "1"))
func nativeTestcontainersJava() async throws {
    try await runJavaTestcontainers(cachedDefaults: false)
}

/// A Maven-offline acceptance using only cached worker images and an isolated JVM home.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_JAVA_DEFAULT"] == "1"))
func nativeJUnitTestcontainersDefaults() async throws {
    try await runJavaTestcontainers(cachedDefaults: true)
}

private func runJavaTestcontainers(cachedDefaults: Bool) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    let example = root + "/examples/testcontainers-java"
    _ = try executablePath("java")
    let runtime = try await NativeRuntime()
    if cachedDefaults {
        for reference in ["alpine:3.22", "nginx:1.27-alpine", "postgres:17-alpine", "testcontainers/ryuk:0.14.0"] {
            _ = try await runtime.image(reference)
        }
    }
    let baseline = cachedDefaults ? try await capturePhase2Profile(runtime) : nil
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter {
        !["DOCKER_", "TESTCONTAINERS_", "RYUK_", "TC_"].contains(where: $0.key.hasPrefix)
            && !["JAVA_TOOL_OPTIONS", "JDK_JAVA_OPTIONS", "_JAVA_OPTIONS", "MAVEN_OPTS", "MAVEN_ARGS"].contains($0.key)
    }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    // docker-java sends every saved login with a classic build, and null for each field without a value.
    // A credential helper leaves an empty entry like this one for Docker Hub.
    let login = Data("fixture:unused".utf8).base64EncodedString()
    let saved: JSON = [
        "auths": ["https://index.docker.io/v1/": [:], "registry.invalid": ["auth": .string(login)]]
    ]
    try saved.data().write(to: URL(fileURLWithPath: environment["DOCKER_CONFIG"]! + "/config.json"))
    let jvmHome = directory + "/jvm-home"
    try privateDirectory(jvmHome)
    let settings = directory + "/settings.xml"
    try Data("<settings/>".utf8).write(to: URL(fileURLWithPath: settings))
    let arguments = [
        "-B", "-s", settings, "-gs", settings, "-f", example + "/pom.xml", "-DargLine=-Duser.home=" + jvmHome,
    ]
    @Sendable func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
        for network in store.snapshot().networks.values { try? await runtime.deleteNetwork(network["Name"].string) }
    }
    do {
        func maven(_ extra: [String], env: [String: String], summary: String) async throws -> String {
            let result = try await ProcessRunner(binary: example + "/mvnw", environment: env).run(
                arguments + extra + ["test"], timeout: .seconds(1200))
            let output = String(decoding: result.stdout + result.stderr, as: UTF8.self)
            try #require(result.code == 0 && output.contains(summary), "\(output.suffix(20000))")
            return output
        }
        let selection = "-Dtest=GenericTest#nginxLifecycle+ryukCleansSession+reuse,ModulesTest#postgresJdbc"
        let defaults = try await maven(
            cachedDefaults ? ["-o", selection] : [], env: environment,
            summary: cachedDefaults
                ? "Tests run: 4, Failures: 0, Errors: 0, Skipped: 1"
                : "Tests run: 12, Failures: 0, Errors: 0, Skipped: 1")
        try #require(defaults.contains("JUnit session left a running Alpine workload and network for privileged Ryuk"))
        if !cachedDefaults {
            environment["TESTCONTAINERS_REUSE_ENABLE"] = "true"
            _ = try await maven(
                ["-Dtest=GenericTest#reuse"], env: environment,
                summary: "Tests run: 1, Failures: 0, Errors: 0, Skipped: 0")
        }
        // Ryuk reaps after its 10-second reconnection timeout, then removes itself.
        let deadline = ContinuousClock.now + .seconds(60)
        while !store.snapshot().containers.isEmpty || !store.snapshot().networks.isEmpty,
            ContinuousClock.now < deadline
        {
            try await Task.sleep(for: .seconds(1))
        }
        try #require(store.snapshot().containers.isEmpty, "Ryuk left containers behind")
        try #require(store.snapshot().networks.isEmpty, "Ryuk left networks behind")
        try #require(store.snapshot().volumes.isEmpty, "test left volumes behind")
        if let baseline {
            try #require(try await capturePhase2Profile(runtime) == baseline)
            print(
                "Default JUnit HTTP, privileged Ryuk and JDBC passed. Session containers and network disappeared; native inventory matched."
            )
        }
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}
