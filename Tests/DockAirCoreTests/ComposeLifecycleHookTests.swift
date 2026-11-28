import Foundation
import Testing

@testable import DockAirCore

private func lifecycleProject(
    _ post: JSON = [], pre: JSON = [], replicas: Int = 1, pod: Bool = false
) throws -> ComposeProject {
    let service: JSON = [
        "image": "alpine", "network_mode": "none", "post_start": post, "pre_stop": pre,
        "scale": .integer(Int64(replicas)),
    ]
    let model: JSON = ["name": "hooks", "services": ["app": service]]
    return try ComposeProject(config: model.data(), enginePodProject: pod ? "hooks" : nil)
}

@Test func composeLifecycleHookValidationRejectsUnsupportedExecBeforeCreate() throws {
    let hook: JSON = ["command": ["worker"]]
    for value: JSON in [
        "worker", [[:]], [["command": []]], [["command": ["", "worker"]]], [["command": "worker"]],
        [["command": ["worker"], "environment": ["bad=name": "value"]]],
        [["command": ["worker"], "working_dir": "relative"]], [["command": ["worker"], "user": "x\0"]],
        [["command": ["worker"], "privileged": true]], [["command": ["worker"], "other": false]],
    ] {
        #expect(throws: APIError.self) { try lifecycleProject(value) }
        #expect(throws: APIError.self) { try lifecycleProject(pre: value) }
    }
    #expect(throws: APIError.self) { try lifecycleProject(.array([hook]), pod: true) }
    #expect(throws: APIError.self) { try lifecycleProject(pre: .array([hook]), pod: true) }
    #expect(try lifecycleProject(pod: true).services[0].hasPostStartHooks == false)
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeLifecycleHookReadsShellwordsAndListCommandsFromCompose() async throws {
    let input = Pipe()
    defer { try? input.fileHandleForReading.close() }
    try input.fileHandleForWriting.write(
        contentsOf: Data(
            """
            services:
              app:
                image: alpine
                post_start:
                  - command: "printf 'two words' ''"
                  - command: ['echo', '$$literal']
                    environment: [HOOK_MISSING, EMPTY=]
                pre_stop:
                  - command: /cleanup
            """.utf8))
    try input.fileHandleForWriting.close()
    let runner = ProcessRunner(binary: "docker-compose", environment: ["DOCKER_HOST": "unix:///dev/null/disabled.sock"])
    let data = try await runner.checked(
        ["-p", "hookyaml", "-f", "-", "config", "--format", "json"], stdin: input.fileHandleForReading)
    let service = try #require(ComposeProject(config: data).services.first)
    #expect(service.postStart.map { $0.config["Cmd"] } == [["printf", "two words", ""], ["echo", "$literal"]])
    #expect(service.postStart[1].config["Env"] == ["EMPTY=", "HOOK_MISSING"])
    #expect(service.preStop[0].config["Cmd"] == ["/cleanup"])
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func composeLifecycleHooksRunOnlyAtRealLifecycleBoundariesAndKeepArgv() async throws {
    let first = ["first", "-x", "two words", "", "$literal"]
    let up: JSON = [
        [
            "command": .strings(first), "user": "42:43", "working_dir": "/tmp",
            "environment": ["YES": "with spaces=", "PATH": nil],
        ],
        ["command": ["second"]],
    ]
    let stop: JSON = [["command": ["stop-first"]], ["command": ["stop-second"]]]
    let startLogs = [first, ["second"]]
    let stopLogs = [["stop-first"], ["stop-second"]]
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        let engine = try ComposeOrchestrator(project: lifecycleProject(up, pre: stop), socket: socket)
        try await engine.run(.up(wait: true))
        let original = try store.container("hooks-app-1")
        #expect(await runtime.executedCommands == startLogs)
        let request = try #require(await runtime.executedRequests.first)
        #expect(request["User"] == "42:43" && request["WorkingDir"] == "/tmp")
        #expect(request["Env"] == ["PATH", "YES=with spaces="])
        try await engine.run(.up(wait: true))
        try await engine.run(.start(wait: true))
        #expect(await runtime.executedCommands == startLogs)
        try await engine.run(.stop())
        try await engine.run(.stop())
        try await engine.run(.start(wait: true))
        try await engine.run(.restart())
        var expected = startLogs + stopLogs + startLogs + stopLogs + startLogs
        #expect(await runtime.executedCommands == expected)
        let updated = try ComposeOrchestrator(
            project: lifecycleProject([["command": ["changed"]]], pre: stop), socket: socket)
        try await updated.run(.up(wait: true))
        #expect(try store.container("hooks-app-1").id != original.id)
        expected += [["changed"]]
        #expect(await runtime.executedCommands == expected)
        try await updated.run(.down)
        #expect(await runtime.executedCommands == expected + stopLogs)
    }
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func composeLifecycleHooksTrackScaledReplicasAndWatchRestarts() async throws {
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        let post: JSON = [["command": ["started"]]]
        let pre: JSON = [["command": ["stopping"]]]
        let engine = try ComposeOrchestrator(project: lifecycleProject(post, pre: pre, replicas: 2), socket: socket)
        try await engine.run(.up(wait: true))
        let second = try store.container("hooks-app-2").id
        let rootIDs: [String: Set<String>] = ["app": [second]]
        var completed = Set<String>()
        try await engine.restartWatchServices(rootIDs: rootIDs, completedIDs: []) { completed.insert($0) }
        #expect(completed == [second])
        try await engine.restartWatchServices(rootIDs: rootIDs, completedIDs: completed) { _ in
            Issue.record("restarted twice")
        }
        let single = try ComposeOrchestrator(project: lifecycleProject(post, pre: pre), socket: socket)
        try await single.run(.up(wait: true))
        #expect(await runtime.executedCommands == [["started"], ["started"], ["stopping"], ["started"]])
    }
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func composeLifecycleHookFailuresPreferBoundedStderrAndLeaveRunningContainers() async throws {
    let hooks: JSON = [["command": ["fail"]], ["command": ["never"]]]
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        let engine = try ComposeOrchestrator(project: lifecycleProject(hooks, pre: hooks), socket: socket)
        let lines = (1...30).map { "diagnostic \($0)" }
        let stderr = lines.joined(separator: "\n") + String(repeating: "\n", count: 4096)
        await runtime.probe(
            code: 23, output: Data("noisy stdout".utf8), stderr: Data(stderr.utf8))
        for operation in [ComposeOperation.up(wait: true), .stop(), .down] {
            do {
                try await engine.run(operation)
                Issue.record("accepted failing lifecycle hook")
            } catch let error as CommandError {
                #expect(error.code == 23)
                #expect(
                    error.description == "app hook exited with status 23: " + lines.suffix(10).joined(separator: "\n"))
            }
            #expect(try await engine.request("/containers/hooks-app-1/json")["State"]["Running"] == true)
        }
        let original = try store.container("hooks-app-1").id
        try await engine.run(.up(wait: true))
        #expect(try store.container("hooks-app-1").id == original)
        #expect(await runtime.executedCommands == [["fail"], ["fail"], ["fail"]])
    }
}
