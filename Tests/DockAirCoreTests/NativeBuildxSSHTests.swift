import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILDX_SSH"] == "1"))
func nativeBuildxForwardsDisposableSSHAgent() async throws {
    try await verifyDisposableBuildSSH(usingCompose: false)
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_BUILD_SSH"] == "1"))
func nativeDockAirComposeBuildSSH() async throws {
    try await verifyDisposableBuildSSH(usingCompose: true)
}

private func verifyDisposableBuildSSH(usingCompose: Bool) async throws {
    if usingCompose {
        try #require(ProcessInfo.processInfo.environment["DOCKAIR_INIT_IMAGE"] == nil, "Use the stock Apple guest")
    }
    let runtime = try await NativeRuntime()
    let baseline = try await capturePhase2Profile(runtime)
    let builder = try #require(baseline.containers["buildkit"], "Configure the managed Apple builder first")
    try #require(["running", "stopped"].contains(builder))
    let base = "mcr.microsoft.com/devcontainers/base:alpine3.22"
    try #require(baseline.images.contains { $0.hasPrefix(base + "|") }, "Cache \(base) with its OpenSSH client first")
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let context = directory + "/context"
    let plugins = directory + "/client/cli-plugins"
    try privateDirectory(context)
    try privateDirectory(plugins)
    for plugin in usingCompose ? ["docker-buildx", "docker-compose"] : ["docker-buildx"] {
        try FileManager.default.createSymbolicLink(
            atPath: plugins + "/" + plugin, withDestinationPath: try executablePath(plugin))
    }
    var environment = ProcessInfo.processInfo.environment.filter {
        !["DOCKER_", "COMPOSE_", "DOCKAIR_", "BUILDX_", "BUILDKIT_", "SSH_"].contains(where: $0.key.hasPrefix)
    }
    environment["DOCKER_CONFIG"] = directory + "/client"
    environment["DOCKER_HOST"] = "unix://" + directory + "/docker.sock"
    let socket = directory + "/agent.sock"
    let agent = Process()
    agent.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-agent")
    agent.arguments = ["-D", "-a", socket]
    agent.environment = environment
    agent.standardInput = FileHandle.nullDevice
    agent.standardOutput = FileHandle.nullDevice
    try agent.run()
    defer {
        if agent.isRunning { agent.terminate() }
        agent.waitUntilExit()
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !FileManager.default.fileExists(atPath: socket), agent.isRunning, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    try #require(agent.isRunning && FileManager.default.fileExists(atPath: socket))
    let keygen = ProcessRunner(binary: "/usr/bin/ssh-keygen", environment: environment)
    let privateKey = directory + "/proof-key"
    _ = try await keygen.checked(["-q", "-t", "ed25519", "-N", "", "-C", "dockair-proof", "-f", privateKey])
    var addEnvironment = environment
    addEnvironment["SSH_AUTH_SOCK"] = socket
    addEnvironment["APPLE_SSH_ADD_BEHAVIOR"] = "openssh"
    _ = try await ProcessRunner(binary: "/usr/bin/ssh-add", environment: addEnvironment).checked([privateKey])
    try FileManager.default.removeItem(atPath: privateKey)
    try FileManager.default.moveItem(atPath: privateKey + ".pub", toPath: context + "/proof.pub")
    let publicKey = try String(contentsOfFile: context + "/proof.pub", encoding: .utf8)
    let signers = directory + "/allowed-signers"
    try Data(("dockair " + publicKey).utf8).write(to: URL(fileURLWithPath: signers))
    let challenge = context + "/challenge"
    try Data(newID().utf8).write(to: URL(fileURLWithPath: challenge))
    let project = "compose-ssh-" + String(newID().prefix(12))
    let image = "dockair.invalid/" + project + ":test"
    let signatureStage = usingCompose ? "FROM \(base)\nUSER root\nLABEL test.dockair.ssh=\(project)" : "FROM scratch"
    try Data(
        """
        FROM \(base) AS proof
        USER root
        COPY challenge proof.pub /proof/
        RUN --mount=type=ssh,id=dockair-proof,target=/run/proof-agent,required=true \
            ssh-keygen -Y sign -f /proof/proof.pub -n dockair /proof/challenge
        RUN test -z "${SSH_AUTH_SOCK:-}" && test ! -e /run/proof-agent
        \(signatureStage)
        COPY --from=proof /proof/challenge.sig /challenge.sig

        """.utf8
    ).write(to: URL(fileURLWithPath: context + "/Dockerfile"))
    // Even the negative control has an available agent. Only the Compose grant may expose it to the build.
    if usingCompose { environment["SSH_AUTH_SOCK"] = socket }
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let cli: ProcessRunner?
    if usingCompose {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let binary =
            ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"]
            ?? repo.appendingPathComponent("bin/dockair").path
        _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
        cli = ProcessRunner(binary: binary, environment: environment)
        try #require(!baseline.images.contains { $0.hasPrefix(image + "|") } && baseline.containers[project] == nil)
    } else {
        cli = nil
    }
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    func stop() async throws {
        var cleanupError: Error?
        do {
            if usingCompose {
                let owned = try await docker.checked(["ps", "-aq", "--filter", "label=test.dockair.ssh=" + project])
                for id in String(decoding: owned, as: UTF8.self).split(whereSeparator: \.isWhitespace) {
                    _ = try await docker.checked(["rm", "-f", String(id)])
                }
                if try await runtime.imageReferenceNames().contains(image) {
                    let view = try JSON.decode(try await docker.checked(["image", "inspect", image]))
                    try #require(view.array.first?["Config"]["Labels"]["test.dockair.ssh"].string == project)
                    try await runtime.untagImage(image)
                }
            }
        } catch {
            cleanupError = error
        }
        await server.stop()
        if builder == "stopped", try await runtime.container("buildkit")["status"]["state"].string == "running" {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
        if let cleanupError { throw cleanupError }
    }
    do {
        let info = try await docker.checked(["buildx", "inspect", "default", "--bootstrap"], timeout: .seconds(90))
        let lines = String(decoding: info, as: UTF8.self).split(separator: "\n").map {
            $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        try #require(lines.contains("Driver: docker"))
        let build = ["buildx", "build", "--builder", "default", "--no-cache", "--network=none", "--progress=plain"]
        let output = directory + "/output"
        func attempt(grant: Bool) async throws -> CommandResult {
            if let cli {
                let file = directory + "/compose.yaml"
                var source = """
                    services:
                      app:
                        image: \(image)
                        network_mode: none
                        pull_policy: never
                        build:
                          context: ./context
                          network: none
                          no_cache: true
                          provenance: false
                    """
                if grant { source += "\n      ssh: ['dockair-proof=./agent.sock']" }
                try Data(source.utf8).write(to: URL(fileURLWithPath: file))
                return try await cli.run(
                    ["compose", "--socket", directory + "/docker.sock", "-p", project, "-f", file, "build", "app"],
                    timeout: .seconds(180))
            }
            let flags =
                grant
                ? ["--ssh", "dockair-proof=" + socket, "--output=type=local,dest=" + output]
                : ["--output=type=cacheonly"]
            return try await docker.run(build + flags + [context], timeout: .seconds(180))
        }
        let missing = try await attempt(grant: false)
        let message = String(decoding: missing.stdout + missing.stderr, as: UTF8.self)
        let reason = try #require(
            message.split(separator: "\n").last { $0.localizedCaseInsensitiveContains("dockair-proof") }, "\(message)")
        try #require(
            missing.code != 0 && !reason.contains("--mount")
                && ["forward", "unset", "not found", "unavailable"].contains(
                    where: reason.localizedCaseInsensitiveContains),
            "Expected BuildKit to reject the missing agent: \(message)")
        if usingCompose { try #require(try await !runtime.imageReferenceNames().contains(image)) }
        let granted = try await attempt(grant: true)
        try #require(granted.code == 0, "\(String(decoding: granted.stderr + granted.stdout, as: UTF8.self))")
        let signature = output + "/challenge.sig"
        if usingCompose {
            // Running the actual loaded image also verifies the Compose exporter, independently of its build output.
            let result = try await docker.checked(
                [
                    "run", "--name", project, "--rm", "--pull", "never", "--network", "none", "--entrypoint",
                    "/bin/cat", image, "/challenge.sig",
                ],
                timeout: .seconds(90))
            try privateDirectory(output)
            try result.write(to: URL(fileURLWithPath: signature))
        } else {
            try #require(try FileManager.default.contentsOfDirectory(atPath: output) == ["challenge.sig"])
        }
        let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: challenge))
        defer { try? input.close() }
        _ = try await keygen.checked(
            ["-Y", "verify", "-I", "dockair", "-f", signers, "-n", "dockair", "-s", signature],
            stdin: input)
        print(
            "\(usingCompose ? "DockAir Compose" : "Buildx") rejected the missing agent. The host verified the guest's Ed25519 signature over a fresh challenge."
        )
    } catch {
        do { try await stop() } catch { Issue.record("SSH fixture cleanup failed: \(error)") }
        throw error
    }
    try await stop()
    try #require(try await capturePhase2Profile(runtime) == baseline, "Buildx SSH test changed the native inventory")
}
