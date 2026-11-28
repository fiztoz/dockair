import Foundation
import Testing

@testable import DockAirCore

@Test func composeRunWithoutDependenciesStillRejectsChangesBetweenVolumeUsageReads() throws {
    let job: JSON = [
        "image": "alpine", "network_mode": "none", "depends_on": ["db": ["condition": "service_started"]],
        "volumes": [["type": "volume", "source": "work", "target": "/work"]],
    ]
    let original: JSON = [
        "name": "once", "volumes": ["work": ["name": "once_work"]],
        "services": ["job": job, "db": ["network_mode": "none", "image": "alpine"]],
    ]
    let project = try ComposeProject(
        config: original.data(), volumeUsageConfigs: [original.data()], serviceWithoutDependencies: "job")
    #expect(project.services.map(\.name) == ["job"] && project.services[0].dependencyRules.isEmpty)
    var changed = original
    changed["services"]["job"]["volumes"] = [["type": "volume", "source": "work", "target": "/other"]]
    do {
        _ = try ComposeProject(
            config: original.data(), volumeUsageConfigs: [changed.data()], serviceWithoutDependencies: "job")
        Issue.record("accepted a mount declaration that changed between config reads")
    } catch let error as APIError {
        #expect(error.message == "Compose service job changed while reading volume usage")
    }
}

@Test(.enabled(if: (try? executablePath("docker")) != nil && (try? executablePath("docker-compose")) != nil))
func composeRunCLIUsesProjectEnvironmentAndPreservesGuestArgv() async throws {
    try await withReplicaFixture { store, _, _, socket in
        let directory = URL(fileURLWithPath: socket).deletingLastPathComponent()
        let input = directory.appendingPathComponent("compose.yaml")
        let envFile = directory.appendingPathComponent("one-off.env")
        let model = """
            services:
              job:
                profiles: [tools]
                image: alpine
                network_mode: none
                depends_on: [db]
                entrypoint: [service-entry]
                command: [default]
                environment: {KEEP: service-default, EMPTY: before}
                volumes: [work:/work]
              db:
                image: alpine
                network_mode: none
                volumes: [work:/data]
            volumes:
              work: {}
            """
        try Data(model.utf8).write(to: input)
        // A key-looking line in a multiline value must never become an independent override.
        try Data("EXAMPLE='first\nOTHER=not-an-override\nlast$$'\n".utf8).write(to: envFile)
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        var env = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("COMPOSE_")
                && !["EXAMPLE", "OTHER", "KEEP"].contains($0.key)
        }
        env["HOST_EXAMPLE"] = "from-process"
        let cli = ProcessRunner(
            binary: repository.appendingPathComponent(".build/debug/dockair").path, environment: env)
        let base = ["compose", "--socket", socket, "-p", "runcli", "-f", input.path, "--env-file", envFile.path]
        let malformed = try await cli.run(base + ["run", "--entrypoint", "unterminated '", "job"])
        #expect(malformed.code != 0)
        #expect(String(decoding: malformed.stderr, as: UTF8.self).contains("invalid command line string"))
        #expect(store.snapshot().containers.isEmpty && store.snapshot().volumes.isEmpty)
        let output = try await cli.checked(
            base + [
                "run", "-d", "-T", "--no-deps", "--name", "chosen-run", "-e", "EXAMPLE", "-e", "OTHER",
                "-e", "HOST_EXAMPLE", "-e", "KEEP=discard", "-e", "KEEP", "-e", "EMPTY=", "-w", "/tmp",
                "-u", "123", "--entrypoint", #"/bin/sh -c 'echo "$1"' ''"#,
                "job", "printf", "%s", "", "--rm", "-e", "--entrypoint",
            ])
        let id = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let job = try store.container(id)
        #expect(job.name == "chosen-run")
        #expect(job.config["Entrypoint"].strings == ["/bin/sh", "-c", #"echo "$1""#, ""])
        #expect(job.config["Cmd"].strings == ["printf", "%s", "", "--rm", "-e", "--entrypoint"])
        #expect(job.config["User"].string == "123" && job.config["WorkingDir"].string == "/tmp")
        #expect(job.config["OpenStdin"].bool && !job.config["Tty"].bool && !job.config["HostConfig"]["AutoRemove"].bool)
        let values = Set(job.config["Env"].strings)
        #expect(
            values.isSuperset(of: [
                "EXAMPLE=first\nOTHER=not-an-override\nlast$$", "HOST_EXAMPLE=from-process",
                "KEEP=service-default", "EMPTY=",
            ]))
        #expect(!values.contains(where: { $0.hasPrefix("OTHER=") || $0 == "KEEP=discard" }))
        #expect(store.snapshot().containers.count == 1)
        #expect(store.snapshot().volumes["runcli_work"]?["Options"] == ["type": "directory"])
        let reset = try await cli.checked(
            base + ["run", "-d", "--entrypoint=", "-T", "--no-deps", "job", "id", "-u", "--entrypoint="])
        let cleared = try store.container(
            String(decoding: reset, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(cleared.config["Entrypoint"] == [] && cleared.config["Cmd"] == ["id", "-u", "--entrypoint="])
    }
}

@Test(.enabled(if: (try? executablePath("docker")) != nil && (try? executablePath("docker-compose")) != nil))
func composeRunCLIJoinsOneOffHooksAndPreservesExitStatus() async throws {
    try await withReplicaFixture { store, runtime, gateway, socket in
        let directory = URL(fileURLWithPath: socket).deletingLastPathComponent()
        let file = directory.appendingPathComponent("compose.yaml")
        try Data(
            """
            services:
              job:
                image: alpine
                network_mode: none
                post_start:
                  - command: [first]
                  - command: [second]
                pre_stop:
                  - command: [quiesce]
              preonly:
                image: alpine
                network_mode: none
                pre_stop:
                  - command: [quiesce]
            """.utf8
        ).write(to: file)
        let log = directory.appendingPathComponent("output")
        try Data().write(to: log)
        await runtime.useLog(log.path)
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let cli = ProcessRunner(binary: repository.appendingPathComponent(".build/debug/dockair").path)
        let base = ["compose", "--socket", socket, "-p", "hooksrun", "-f", file.path, "run", "-T", "--no-deps"]
        _ = try await cli.checked(base + ["-d", "preonly"])
        #expect(await runtime.executedCommands.isEmpty)
        let detached = try await cli.checked(base + ["-d", "--name", "hooks-detached", "job"])
        let id = String(decoding: detached, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(try store.container(id).name == "hooks-detached")
        #expect(await runtime.executedCommands == [["first"], ["second"]])

        await runtime.probe(code: 9, output: Data("hook diagnostic".utf8))
        let failedHook = try await cli.run(base + ["-d", "--name", "hooks-failed", "job"])
        #expect(failedHook.code != 0)
        #expect(
            String(decoding: failedHook.stderr, as: UTF8.self).contains("hook exited with status 9: hook diagnostic"))
        #expect(try store.container("hooks-failed").id.count == 64)
        #expect(await runtime.executedCommands == [["first"], ["second"], ["first"]])

        let process = ControlledProcess()
        await runtime.holdProcess(process)
        async let foreground = cli.run(base + ["--rm", "--name", "hooks-attached", "job", "exit-task"])
        let deadline = ContinuousClock.now + .seconds(10)
        while await runtime.executedCommands.count < 4 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(
            await runtime.executedCommands.count == 4, "the attached client must run the hook while the job is alive")
        await process.finish(37)
        try await eventually { try store.container("hooks-attached").exitCode == 37 }
        let job = try store.container("hooks-attached")
        await runtime.stop(job.runtimeName, seconds: 0, signal: nil)
        await gateway.reconcile()
        let result = try await foreground
        #expect(result.code == 37, "guest failure takes precedence over hook failure")
        #expect(throws: APIError.self) { try store.container(job.id) }
        #expect(!String(decoding: result.stderr, as: UTF8.self).contains("hook diagnostic"))
        #expect(await runtime.executedCommands == [["first"], ["second"], ["first"], ["first"]])

        await runtime.setStartFailure(true)
        let failedStart = try await cli.run(
            base + ["-d", "--name", "hooks-never-started", "job"], timeout: .seconds(10))
        #expect(failedStart.code != 0)
        #expect(String(decoding: failedStart.stderr, as: UTF8.self).contains("fixture start failure"))
        #expect(await runtime.executedCommands.count == 4)
    }
}
