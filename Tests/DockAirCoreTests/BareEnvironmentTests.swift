import Containerization
import Foundation
import Testing

@testable import DockAirCore

/// Compose sends a listed but unset variable as a bare `NAME` (Plausible lists two dozen).
/// Moby unsets it: `merge` skips the image's value and `ReplaceOrAppendEnvValues` drops it.
@Test func bareEnvironmentNamesUnsetLikeMoby() throws {
    try validateEnvironment(["A=1", "B"], workingDirectory: "")
    for entry in ["", "=value", "A\0B"] {
        #expect(throws: APIError.self, "\(entry)") { try validateEnvironment([entry], workingDirectory: "") }
    }
    var config: JSON = ["Env": ["B", "C=", "D=3"]]
    mergeImageConfig(&config, image: ["Env": ["A=1", "B=2", "C=default"]])
    #expect(config["Env"].strings == ["B", "C=", "D=3", "A=1"])
}

@Test func bareEnvironmentDuplicatesFollowMobyForDaemonDefaultsAndAppVariables() {
    let request = ["A=1", "A", "B", "B=2", "C=one", "C=two", "D", "PATH=gone", "PATH", "TERM=keep", "TERM"]
    let image = ["A=image", "B=image", "C=image", "D=image", "INHERITED=image", "PATH=/bin", "TERM=xterm"]
    let config = mergedImageEnvironment(request, image: image)
    #expect(config == request + ["INHERITED=image"])
    let process = processEnvironmentOverrides(config, tty: false)
    let expected: [String: String?] = [
        "A": "1", "B": "2", "C": "two", "D": nil, "PATH": nil, "TERM": "keep", "INHERITED": "image",
    ]
    #expect(process == expected)
    var tty = expected
    tty.updateValue(nil, forKey: "TERM")
    #expect(processEnvironmentOverrides(config, tty: true) == tty)
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeEnvironmentPreservesUnsetEmptyAndInheritedVariables() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let yaml = """
        services:
          app:
            image: alpine
            network_mode: none
            environment:
              - UNSET=previous
              - UNSET
              - EMPTY
              - EMPTY=
              - HOST_VALUE
              - A=value=with=equals
              - A1=prefix
        """
    let file = URL(fileURLWithPath: directory + "/compose.yaml")
    try Data(yaml.utf8).write(to: file)
    let compose = ProcessRunner(
        binary: try executablePath("docker-compose"),
        environment: [
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "", "DOCKER_CONFIG": directory,
            "DOCKER_HOST": "unix:///dev/null/disabled.sock", "HOST_VALUE": "client",
        ])
    let rendered = try await compose.checked(["-p", "envtest", "-f", file.path, "config", "--format", "json"])
    let project = try ComposeProject(config: rendered)
    let service = try #require(project.services.first)
    let expected = ["A1=prefix", "A=value=with=equals", "EMPTY=", "HOST_VALUE=client", "UNSET"]
    #expect(service.config["Env"].strings == expected)
}

@Test func composeEnvironmentRejectsMalformedCanonicalValues() throws {
    for environment: JSON in [["X": true], ["X": 7], ["X": []], ["X"], ["": nil], ["X": "nul\0value"]] {
        let model: JSON = [
            "name": "envtest",
            "services": ["app": ["image": "alpine", "network_mode": "none", "environment": environment]],
        ]
        #expect(throws: APIError.self) { try ComposeProject(config: model.data()) }
    }
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func bareEnvironmentDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: FixtureRuntime()), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && $0.key != "DOCKAIR_UNSET_PROOF"
    }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        // The CLI sends `-e NAME` bare when NAME is not set in its own environment.
        let created = try await docker.run([
            "create", "-e", "DOCKAIR_UNSET_PROOF", "-e", "SET=1", "alpine:3.22", "true",
        ])
        #expect(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
        let record = try #require(store.snapshot().containers.values.first)
        let env = record.config["Env"].strings
        #expect(env.contains("DOCKAIR_UNSET_PROOF") && env.contains("SET=1"), "\(env)")
        let inspected = try JSON.decode(try await docker.checked(["inspect", record.name]))
        #expect(inspected.array.first?["Config"]["Env"].strings == env)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

/// The gateway's own environment must never fill in a bare name, at create or in exec.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeBareEnvironmentIsUnset() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    setenv("DOCKAIR_HOST_SECRET", "leaked", 1)
    defer { unsetenv("DOCKAIR_HOST_SECRET") }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("DOCKER_") && !["DOCKAIR_HOST_SECRET", "PATH", "PYTHON_VERSION"].contains($0.key)
    }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let name = "dockair-bare-env-" + newID().prefix(10)
    @Sendable func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
    }
    do {
        let image = "python:3.12-alpine"
        let imageEnv = try JSON.decode(try await docker.checked(["image", "inspect", image]))
        let defaults = try #require(imageEnv.array.first?["Config"]["Env"].strings)
        try #require(defaults.contains { $0.hasPrefix("PYTHON_VERSION=") })
        let started = try await docker.run(
            [
                "run", "-d", "--pull", "never", "--name", String(name), "-e", "DOCKAIR_HOST_SECRET", "-e", "PATH",
                "-e", "PYTHON_VERSION", "-e", "KEPT=yes", image, "/bin/sleep", "60",
            ], timeout: .seconds(120))
        try #require(started.code == 0, "\(String(decoding: started.stderr, as: UTF8.self))")
        let inspected = try JSON.decode(try await docker.checked(["inspect", String(name)]))
        let declared = try #require(inspected.array.first?["Config"]["Env"].strings)
        #expect(declared.contains("PATH") && declared.contains("PYTHON_VERSION"))
        let pidOne = try await docker.checked(["exec", String(name), "/bin/cat", "/proc/1/environ"])
        let entries = pidOne.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        #expect(entries.contains("KEPT=yes"))
        #expect(!entries.contains { $0.hasPrefix("DOCKAIR_HOST_SECRET=") })
        #expect(!entries.contains { $0.hasPrefix("PYTHON_VERSION=") })
        // vminitd inserts its own PATH after receiving the OCI spec, including for an absolute executable.
        #expect(entries.contains("PATH=" + LinuxProcessConfiguration.defaultPath))
        let exec = try await docker.run([
            "exec", "-e", "KEPT", "-e", "DOCKAIR_HOST_SECRET", String(name), "/bin/sh", "-c",
            #"echo "${DOCKAIR_HOST_SECRET-unset} ${KEPT-unset}""#,
        ])
        #expect(String(decoding: exec.stdout, as: UTF8.self) == "unset unset\n")
        await cleanup()
    } catch {
        await cleanup()
        throw error
    }
}
