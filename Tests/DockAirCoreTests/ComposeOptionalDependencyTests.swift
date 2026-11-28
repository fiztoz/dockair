import Foundation
import Testing

@testable import DockAirCore

private func optionalModel(_ condition: String = "service_completed_successfully", required: Bool = false) -> JSON {
    [
        "name": "optional",
        "services": [
            "job": ["image": "alpine", "network_mode": "none"],
            "app": [
                "image": "alpine", "network_mode": "none",
                "depends_on": ["job": ["condition": .string(condition), "required": .bool(required)]],
            ],
        ],
    ]
}

@Test(arguments: [false, true]) func composeWaitTimeoutAppliesToDependenciesWithoutAProjectWait(optional: Bool)
    async throws
{
    try await withComposeRecreationFixture { _, store, _, _, socket in
        let compose = try ComposeOrchestrator(
            project: ComposeProject(config: optionalModel(required: !optional).data()), socket: socket)
        if optional {
            try await compose.run(.up(wait: false, waitTimeout: 1))
            #expect(try store.container("optional-app-1").name == "optional-app-1")
        } else {
            try await expectComposeFailure(504, containing: "timeout waiting for dependencies") {
                try await compose.run(.up(wait: false, waitTimeout: 1))
            }
            #expect(store.snapshot().containers.count == 1)
        }
        try await compose.run(.down)
    }
}

@Test(.timeLimit(.minutes(1))) func composeProjectWaitObservesFailureWhileAnotherServiceIsStillStarting() async throws {
    try await withComposeRecreationFixture { _, store, _, gateway, socket in
        let service: JSON = [
            "image": "alpine", "network_mode": "none",
            "healthcheck": ["test": ["CMD", "probe"], "interval": "1h", "retries": 1],
        ]
        let model: JSON = ["name": "timed", "services": ["a": service, "b": service]]
        let compose = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        try await compose.run(.up(wait: false))
        let first = try store.container("timed-a-1")
        let second = try store.container("timed-b-1")
        let runID = try #require(second.runID)
        let options = try #require(HealthOptions(second.config))
        await gateway.recordHealth(
            second, runID: runID, started: second.observedStart, result: ["ExitCode": 1], options: options)
        try #require(await gateway.healthStates[second.id]?.status == "unhealthy")
        // A serial wait would stay on a until the test runner cancels it. Allow a loaded gateway time to answer.
        try await expectComposeFailure(409, containing: "service b is unhealthy") {
            try await compose.run(.up(wait: true))
        }
        #expect(await gateway.healthStates[first.id]?.status == "starting")
        try await compose.run(.down)
    }
}

@Test func composeStartWaitTimeoutLeavesTheSameUnreadyServiceRunning() async throws {
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        let model: JSON = [
            "name": "timed",
            "services": [
                "app": [
                    "image": "alpine", "network_mode": "none",
                    "healthcheck": ["test": ["CMD", "probe"], "interval": "1h"],
                ]
            ],
        ]
        let compose = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        try await compose.run(.up(wait: false, waitTimeout: 1))
        let app = try store.container("timed-app-1")
        try await compose.run(.stop())
        try await expectComposeFailure(504, containing: "application not healthy after 1s") {
            try await compose.run(.start(wait: true, waitTimeout: 1))
        }
        #expect(try store.container("timed-app-1").id == app.id)
        #expect(try await containerState(runtime.container(app.runtimeName)) == "running")
        try await compose.run(.down)
    }
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeOptionalDependenciesNormalizeInactiveProfilesAndExtensions() async throws {
    let text = """
        x-stock: &stock
          image: alpine
          network_mode: none
          labels: [x-proof=retained]
          environment: [x-env=kept]
        services:
          app:
            <<: *stock
            depends_on: {job: {condition: service_completed_successfully, required: false}}
          job:
            <<: *stock
            profiles: [tools]
        """
    func project(_ args: [String]) async throws -> (JSON, ComposeProject) {
        let runner = ProcessRunner(
            binary: try executablePath("docker-compose"),
            environment: [
                "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "", "DOCKER_CONFIG": "/var/empty",
                "DOCKER_HOST": "unix:///dev/null/disabled.sock",
            ])
        let input = Pipe()
        defer { try? input.fileHandleForReading.close() }
        try input.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        try input.fileHandleForWriting.close()
        let data = try await runner.checked(["-p", "optional", "-f", "-"] + args, stdin: input.fileHandleForReading)
        return try (JSON.decode(data), ComposeProject(config: data))
    }
    let (raw, inactive) = try await project(["config", "--format", "json"])
    #expect(raw["x-stock"] != .null)
    let app = try #require(inactive.services.first)
    #expect(inactive.services.count == 1 && app.dependencies["job"] == "service_completed_successfully")
    #expect(app.config["Image"] == "alpine" && app.config["Labels"]["x-proof"] == "retained")
    #expect(app.config["Env"].strings == ["x-env=kept"])
    let (_, targeted) = try await project(["config", "--format", "json", "--", "app"])
    #expect(targeted.services.count == 1 && targeted.services[0].dependencies.isEmpty)
    let (_, active) = try await project(["--profile", "tools", "config", "--format", "json"])
    #expect(active.services.map(\.name) == ["job", "app"])

    var invalid = raw
    invalid["xstock"] = [:]
    #expect(throws: APIError.self) { try ComposeProject(config: invalid.data()) }
    invalid = raw
    invalid["services"]["app"]["depends_on"]["job"]["required"] = true
    #expect(throws: APIError.self) { try ComposeProject(config: invalid.data()) }
    invalid["services"]["app"]["depends_on"]["job"]["required"] = "false"
    #expect(throws: APIError.self) { try ComposeProject(config: invalid.data()) }
    invalid = raw
    invalid["services"]["app"]["depends_on"]["job"]["restart"] = true
    let restarting = try ComposeProject(config: invalid.data())
    #expect(restarting.services.first?.dependencyRules["job"]?.restart == true)
    invalid["services"]["app"]["depends_on"]["job"]["restart"] = "true"
    #expect(throws: APIError.self) { try ComposeProject(config: invalid.data()) }
}

@Test(arguments: [false, true])
func composeOptionalDependenciesAllowTheConsumerBeforeTheProjectWideWait(wait: Bool) async throws {
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        let compose = try ComposeOrchestrator(project: ComposeProject(config: optionalModel().data()), socket: socket)
        let job = ControlledProcess()
        await runtime.holdProcess(job)
        let up = Task { try await compose.run(.up(wait: wait)) }
        defer { up.cancel() }
        try await eventually { await job.waitCount > 0 }
        await runtime.holdProcess(ControlledProcess())
        await job.finish(23)
        if wait {
            try await expectComposeFailure(409, containing: "job exited with code 23") { try await up.value }
        } else {
            try await up.value
        }
        let app = try store.container("optional-app-1")
        #expect(try await containerState(runtime.container(app.runtimeName)) == "running")
        try await compose.run(.down)
    }
}

@Test(arguments: [false, true])
func composeOptionalDependenciesTreatAnUnhealthyJobAsAnEdgeFailure(required: Bool) async throws {
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        var model = optionalModel("service_healthy", required: required)
        model["services"]["job"]["healthcheck"] = ["test": ["CMD", "probe"], "interval": "1ms", "retries": 1]
        await runtime.probe(code: 1)
        let compose = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        if required {
            try await expectComposeFailure(409, containing: "job is unhealthy") {
                try await compose.run(.up(wait: false))
            }
            #expect(store.snapshot().containers.count == 1)
        } else {
            try await compose.run(.up(wait: false))
            #expect(store.snapshot().containers.count == 2)
        }
        try await compose.run(.down)
    }
}

@Test func composeOptionalDependenciesDoNotMaskEngineFailuresDuringAWait() async throws {
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        let compose = try ComposeOrchestrator(project: ComposeProject(config: optionalModel().data()), socket: socket)
        let job = ControlledProcess()
        await runtime.holdProcess(job)
        let up = Task { try await compose.run(.up(wait: false)) }
        defer { up.cancel() }
        try await eventually { await job.waitCount > 0 }
        let record = try store.container("optional-job-1")
        try store.update { $0.containers[record.id] = nil }
        try await expectComposeFailure(404, containing: record.id) { try await up.value }
        #expect(store.snapshot().containers.isEmpty)
        await job.finish(0)
    }
}

@Test func composeOptionalDependenciesShareRequiredWaitsForTheSameCondition() async throws {
    try await withComposeRecreationFixture { _, store, runtime, _, socket in
        var model = optionalModel()
        model["services"]["strict"] = optionalModel(required: true)["services"]["app"]
        let engine = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        let job = ControlledProcess()
        await runtime.holdProcess(job)
        let up = Task { try await engine.run(.up(wait: false)) }
        defer { up.cancel() }
        try await eventually { await job.waitCount > 0 }
        await job.finish(23)
        try await expectComposeFailure(409, containing: "job exited with code 23") { try await up.value }
        #expect(store.snapshot().containers.values.map(\.name) == ["optional-job-1"])
        try await engine.run(.down)
    }
}
