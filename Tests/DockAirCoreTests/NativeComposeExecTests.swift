import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_EXEC"] == "1"))
func nativeDockAirComposeExec() async throws {
    let runtime = try await NativeRuntime()
    _ = try await runtime.image("python:3.12-alpine")
    let baseline = try await capturePhase2Profile(runtime)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let directory = try temporaryDirectory()
    let project = "exec-" + String(newID().prefix(12))
    let customName = project + "-toolbox"
    let file = URL(fileURLWithPath: directory + "/compose.yaml")
    try Data(
        """
        services:
          api:
            profiles: [tools]
            container_name: \(customName)
            image: python:3.12-alpine
            pull_policy: never
            network_mode: none
            command: ["sleep", "600"]
        """.utf8
    ).write(to: file)
    let client = directory + "/client"
    try privateDirectory(client + "/cli-plugins")
    try FileManager.default.createSymbolicLink(
        atPath: client + "/cli-plugins/docker-compose", withDestinationPath: try executablePath("docker-compose"))
    let state = directory + "/state"
    let socket = directory + "/docker.sock"
    let endpoint = ["--socket", socket, "--data-dir", state]
    var environment = ProcessInfo.processInfo.environment.filter {
        !["DOCKER_", "DOCKAIR_", "COMPOSE_"].contains(where: $0.key.hasPrefix)
    }
    environment["DOCKER_CONFIG"] = client
    environment["DOCKER_HOST"] = "unix://" + socket
    environment["DOCKAIR_DEFAULT_NETWORK_ANCHOR"] = "0"
    let cli = ProcessRunner(binary: binary, environment: environment)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    func compose(_ name: String) -> [String] { ["compose", "--socket", socket, "-p", name, "-f", file.path] }
    func inspect() async throws -> JSON {
        let result = try await docker.checked(["container", "inspect", customName])
        return try #require(try JSON.decode(result).array.first)
    }
    func execWithInput(_ arguments: [String], input: String) async throws -> CommandResult {
        let pipe = Pipe()
        defer { try? pipe.fileHandleForReading.close() }
        try pipe.fileHandleForWriting.write(contentsOf: Data(input.utf8))
        try pipe.fileHandleForWriting.close()
        let exec = ["compose", "-p", project, "-f", file.path, "exec", "--socket", socket, "-T"]
        return try await cli.run(exec + arguments, stdin: pipe.fileHandleForReading)
    }
    func requireExecRefused(_ name: String) async throws {
        let command = ["exec", "-T", "api", "python3", "-c", "print('entered-toolbox')"]
        let result = try await cli.run(compose(name) + command)
        try #require(result.code != 0)
        try #require(result.stdout.isEmpty)
        try #require(!result.stderr.isEmpty)
    }
    func cleanup() async throws {
        var teardownError: (any Error)?
        do {
            _ = try await cli.checked(compose(project) + ["--profile", "tools", "down"], timeout: .seconds(90))
        } catch { teardownError = error }
        do { _ = try await cli.checked(["stop"] + endpoint) } catch { teardownError = error }
        try #require(try await capturePhase2Profile(runtime) == baseline, "Retained fixture \(directory)")
        if let teardownError { throw teardownError }
        let saved = try Store(directory: state).snapshot()
        try #require(saved.containers.isEmpty && saved.networks.isEmpty && saved.volumes.isEmpty)
        try FileManager.default.removeItem(atPath: directory)
    }
    _ = try await cli.checked(["start"] + endpoint)
    do {
        _ = try await cli.checked(compose(project) + ["up", "-d", "--wait", "api"], timeout: .seconds(120))
        let service = try await inspect()
        let id = service["Id"].string
        try #require(!id.isEmpty && service["Name"].string == "/" + customName && service["State"]["Running"].bool)
        try #require(service["Config"]["Labels"]["com.dockair.compose.service"].string == "api")

        // A developer command consumes the original pipe even after Compose has loaded the profiled project.
        let formatted = try await execWithInput(
            ["api", "python3", "-m", "json.tool", "--sort-keys", "--compact"], input: "{\"z\": 2, \"a\": 1}\n")
        try #require(formatted.code == 0, "\(String(decoding: formatted.stderr, as: UTF8.self))")
        try #require(String(decoding: formatted.stdout, as: UTF8.self) == "{\"a\":1,\"z\":2}\n")
        try #require(formatted.stderr.isEmpty)

        let probe = """
            import json, os, sys
            print(json.dumps([sys.stdin.read(), os.environ['EXEC_TEST'], str(os.getuid()),
                              str(os.getgid()), os.getcwd(), *sys.argv[1:]]))
            print('command diagnostic', file=sys.stderr)
            sys.exit(37)
            """
        let payload = "input \(newID())\nsecond line\n"
        let arguments = ["--help", "-p", "two words", "", "--", "-T"]
        let options = ["-e", "EXEC_TEST=one two=three", "-u", "65534:65534", "-w", "/tmp"]
        let executed = try await execWithInput(options + ["api", "python3", "-c", probe] + arguments, input: payload)
        try #require(executed.code == 37, "\(String(decoding: executed.stderr, as: UTF8.self))")
        try #require(
            try JSON.decode(executed.stdout).strings == [payload, "one two=three", "65534", "65534", "/tmp"] + arguments
        )
        try #require(String(decoding: executed.stderr, as: UTF8.self) == "command diagnostic\n")

        // The detached exec must return before the guest receives the signal file.
        let background = "while [ ! -f /tmp/release-job ]; do sleep 0.1; done; printf done > /tmp/finished-job"
        let detached = try await cli.run(compose(project) + ["exec", "-d", "api", "sh", "-ec", background])
        try #require(detached.code == 0 && detached.stdout.isEmpty)
        let release =
            "touch /tmp/release-job; for i in 1 2 3 4 5; do [ -s /tmp/finished-job ] && break; sleep 1; done; cat /tmp/finished-job"
        let done = try await cli.checked(compose(project) + ["exec", "-T", "api", "sh", "-ec", release])
        try #require(done == Data("done".utf8))

        // Give DockAir a controlling terminal and let the guest distinguish terminal mode from ordinary pipes.
        let terminalHost = """
            import fcntl, os, pty, select, subprocess, sys, termios
            master, slave = pty.openpty()
            def own_terminal():
                os.setsid()
                fcntl.ioctl(0, termios.TIOCSCTTY, 0)
            try:
                result = subprocess.run(sys.argv[1:], stdin=slave, stdout=slave, stderr=slave,
                                        preexec_fn=own_terminal, timeout=25)
                if result.returncode != 17:
                    if select.select([master], [], [], 0)[0]:
                        sys.stderr.buffer.write(os.read(master, 4096))
                    sys.exit('terminal command exited with ' + str(result.returncode))
            finally:
                os.close(slave)
                os.close(master)
            """
        let terminalGuest = "import os, sys; sys.exit(17 if all(os.isatty(fd) for fd in (0, 1, 2)) else 23)"
        let python = ProcessRunner(binary: "/usr/bin/python3", environment: environment)
        _ = try await python.checked(
            ["-c", terminalHost, binary] + compose(project) + ["exec", "api", "python3", "-c", terminalGuest])

        // Both project models resolve the same explicit container_name. Only its owning project can enter it.
        try await requireExecRefused(project + "-other")
        let stillRunning = try await inspect()
        try #require(stillRunning["Id"].string == id && stillRunning["State"]["Running"].bool)
        _ = try await cli.checked(compose(project) + ["stop", "api"], timeout: .seconds(90))
        try await requireExecRefused(project)
        let stopped = try await inspect()
        try #require(stopped["Id"].string == id && !stopped["State"]["Running"].bool)
    } catch {
        do { try await cleanup() } catch {
            Issue.record("Compose exec cleanup failed; retained \(directory): \(error)")
        }
        throw error
    }
    try await cleanup()
}
