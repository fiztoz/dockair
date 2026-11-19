import Foundation
import Testing

@testable import DockAirCore

@Test func validatesSupervisionBeforeCreatingResources() throws {
    for name in ["no", "always", "unless-stopped", "on-failure"] {
        try validateCreate(["Image": "alpine", "HostConfig": ["RestartPolicy": ["Name": .string(name)]]])
    }
    for policy: JSON in [
        ["Name": "other"], ["Name": "always", "MaximumRetryCount": 1], ["Name": "on-failure", "MaximumRetryCount": -1],
        ["MaximumRetryCount": "3"],
    ] {
        #expect(throws: (any Error).self) {
            try validateCreate(["Image": "alpine", "HostConfig": ["RestartPolicy": policy]])
        }
    }
    for health: JSON in [
        ["Test": ["bad"]], ["Test": ["NONE", "extra"]], ["Test": ["CMD"]], ["Test": ["CMD-SHELL", "true", "extra"]],
        ["Test": ["CMD", "a\0b"]], ["Timeout": 1], ["Interval": -1], ["StartPeriod": -1], ["Retries": -1],
        ["Retries": true],
    ] {
        #expect(throws: (any Error).self) { try validateCreate(["Image": "alpine", "Healthcheck": health]) }
    }
}

@Test func healthcheckInheritanceOverridesAndDisable() throws {
    let image: JSON = [
        "Healthcheck": ["Test": ["CMD-SHELL", "probe"], "Interval": 7_000_000_000, "Retries": 4],
        "Shell": ["/bin/ash", "-c"],
    ]
    var config: JSON = ["Healthcheck": ["Timeout": 1_000_000_000]]
    try mergeHealthcheck(&config, image: image)
    let options = try #require(HealthOptions(config))
    #expect(options.command == ["/bin/ash", "-c", "probe"])
    #expect(options.interval == 7_000_000_000 && options.timeout == 1_000_000_000 && options.retries == 4)
    config = ["Healthcheck": ["Test": ["NONE"]]]
    try mergeHealthcheck(&config, image: image)
    #expect(HealthOptions(config) == nil)
    config = ["Healthcheck": ["Test": ["CMD", "true"]]]
    try mergeHealthcheck(&config, image: image)
    #expect(HealthOptions(config)?.command == ["true"])
}

@Test func healthStartupGraceRecoveryAndBoundedHistory() throws {
    let start = Date()
    let options = try #require(
        HealthOptions(["Healthcheck": ["Test": ["CMD", "probe"], "StartPeriod": 10_000_000_000, "Retries": 2]]))
    var state = HealthState(runID: "first", started: start)
    let failed: JSON = ["ExitCode": 1]
    state.record(failed, options: options, probeStarted: start.addingTimeInterval(1))
    #expect(state.status == "starting" && state.failures == 0)
    state.record(["ExitCode": 0], options: options, probeStarted: start.addingTimeInterval(2))
    state.record(failed, options: options, probeStarted: start.addingTimeInterval(3))
    #expect(state.status == "healthy" && state.failures == 1)
    state.record(failed, options: options, probeStarted: start.addingTimeInterval(4))
    #expect(state.status == "unhealthy")
    for _ in 0..<8 { state.record(["ExitCode": 0], options: options, probeStarted: start.addingTimeInterval(5)) }
    #expect(state.status == "healthy" && state.failures == 0 && state.log.count == 5)
}

@Test func healthProbeTimeoutCancelsExecAndBoundsOutput() async throws {
    let runtime = FixtureRuntime()
    let options = try #require(HealthOptions(["Healthcheck": ["Test": ["CMD", "probe"], "Timeout": 10_000_000]]))
    await runtime.probe(code: 1, output: Data(repeating: 65, count: 100_000), delay: .seconds(30))
    let result = try await runHealthProbe(runtime: runtime, name: "fixture", options: options)
    #expect(parsedDate(result["Start"].string) != nil)
    #expect(parsedDate(result["End"].string) != nil)
    #expect(result["ExitCode"].int == -1)
    #expect(result["Output"].string.hasPrefix("Health check exceeded timeout"))
    #expect(result["Output"].string.utf8.count == 4096)
    #expect(await runtime.cancelledExecutions == 1)
    await runtime.probe(code: 7, output: Data("diagnostic".utf8))
    let next = try await runHealthProbe(runtime: runtime, name: "fixture", options: options)
    #expect(next["ExitCode"].int == 7 && next["Output"].string == "diagnostic")
    await runtime.probe(code: 1, output: Data(repeating: 255, count: 10_000))
    let binary = try await runHealthProbe(runtime: runtime, name: "fixture", options: options)
    #expect(binary["Output"].string.utf8.count <= 4096)
}

@Test func healthProbeTimeoutBeginsAfterExecStarts() async throws {
    let runtime = FixtureRuntime()
    let options = try #require(HealthOptions(["Healthcheck": ["Test": ["CMD", "probe"], "Timeout": 50_000_000]]))
    // Startup exceeds the probe budget, but the command itself succeeds immediately.
    await runtime.probe(code: 0, output: Data("ready".utf8), startDelay: .milliseconds(200))
    let result = try await runHealthProbe(runtime: runtime, name: "fixture", options: options)
    #expect(result["ExitCode"].int == 0 && result["Output"].string == "ready")
    #expect(await runtime.cancelledExecutions == 0)
}

@Test func healthProbeStartupTimeoutCancelsPendingExec() async throws {
    let runtime = FixtureRuntime()
    let options = try #require(HealthOptions(["Healthcheck": ["Test": ["CMD", "probe"]]]))
    await runtime.probe(code: 0, startDelay: .seconds(30))
    let result = try await runHealthProbe(
        runtime: runtime, name: "fixture", options: options, startTimeout: .milliseconds(20))
    #expect(result["ExitCode"].int == -1)
    #expect(result["Output"].string.hasPrefix("Health check timed out starting exec"))
    #expect(await runtime.startedExecutions == 0)
    #expect(await runtime.cancelledExecutions == 1)
}

@Test(arguments: [false, true]) func healthProbeCancellationDrainsExec(afterStart: Bool) async throws {
    let runtime = FixtureRuntime()
    let options = try #require(HealthOptions(["Healthcheck": ["Test": ["CMD", "probe"]]]))
    await runtime.probe(code: 0, delay: .seconds(30), startDelay: afterStart ? .zero : .seconds(30))
    let probe = Task { try await runHealthProbe(runtime: runtime, name: "fixture", options: options) }
    defer { probe.cancel() }
    try await eventually { await runtime.executionCount == 1 }
    if afterStart { try await eventually { await runtime.startedExecutions == 1 } }
    probe.cancel()
    await #expect(throws: CancellationError.self) { try await probe.value }
    #expect(await runtime.cancelledExecutions == 1)
}

private func supervisedContainer(
    _ gateway: Gateway, name: String, policy: String, retries: Int64 = 0, health: JSON = .null, labels: JSON = [:]
) async throws -> String {
    let response = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=" + name,
            body: JSON.object([
                "Image": "alpine", "Healthcheck": health, "Labels": labels,
                "HostConfig": [
                    "NetworkMode": "none",
                    "RestartPolicy": ["Name": .string(policy), "MaximumRetryCount": .integer(retries)],
                ],
            ]).data()))
    #expect(response.status == 201)
    return try JSON.decode(response.body)["Id"].string
}

private func start(_ gateway: Gateway, _ id: String) async throws {
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/\(id)/start")).status == 204)
}

@Test func restartsFailedRunsToLimitAndWaitsForFinalExit() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    await gateway.reconcile()
    let id = try await supervisedContainer(
        gateway, name: "retry-limit", policy: "on-failure", retries: 2, labels: ["image": "wrong", "team": "ci"])
    var process = ControlledProcess()
    await runtime.holdProcess(process)
    try await start(gateway, id)
    for count in 0...2 {
        await runtime.stop("retry-limit", seconds: 0, signal: nil)
        await process.finish(7)
        try await eventually { store.snapshot().containers[id]?.exitCode == 7 }
        let record = try store.container(id)
        #expect(record.restartCount == count)
        #expect(record.restartPending == (count < 2))
        if count < 2 {
            let inspected = await gateway.handle(try Request(method: "GET", uri: "/containers/\(id)/json"))
            #expect(try JSON.decode(inspected.body)["State"]["Restarting"].bool)
            process = ControlledProcess()
            await runtime.holdProcess(process)
            await gateway.makeRestartDue(id)
            await gateway.reconcile()
            #expect(await runtime.startCount == count + 2)
        }
    }
    let waited = await gateway.handle(try Request(method: "POST", uri: "/containers/\(id)/wait"))
    #expect(try JSON.decode(waited.body)["StatusCode"].int == 7)
    await gateway.reconcile()
    #expect(await runtime.startCount == 3)
    let starts = await gateway.eventHistory.events.filter { $0["Action"] == "start" }
    #expect(starts.count == 3)
    #expect(
        starts.allSatisfy {
            $0["Actor"] == ["ID": .string(id), "Attributes": ["name": "retry-limit", "image": "alpine", "team": "ci"]]
        })
    await gateway.closeStreams()
}

extension Gateway {
    fileprivate func makeRestartDue(_ id: String) { restartDeadlines[id] = .distantPast }
}

@Test func removeAfterWaitAllowsNativeTeardownToFinish() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    await runtime.requireStoppedForDeletion()
    let gateway = Gateway(store: store, runtime: runtime)
    let id = try await supervisedContainer(gateway, name: "remove-after-wait", policy: "no")
    let process = ControlledProcess()
    await runtime.holdProcess(process)
    try await start(gateway, id)
    await process.finish(23)
    try await eventually { try store.container(id).exitCode == 23 }
    let teardown = Task {
        try await Task.sleep(for: .milliseconds(100))
        await runtime.stop("remove-after-wait", seconds: 0, signal: nil)
    }
    let removed = await gateway.handle(try Request(method: "DELETE", uri: "/containers/\(id)"))
    #expect(removed.status == 204)
    try await teardown.value
    await gateway.closeStreams()
}

@Test func pendingRestartSurvivesGatewayRecoveryDuringNativeTeardown() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let first = Gateway(store: store, runtime: runtime)
    await first.reconcile()
    let id = try await supervisedContainer(first, name: "teardown-recovery", policy: "always")
    let process = ControlledProcess()
    await runtime.holdProcess(process)
    try await start(first, id)
    // Keep the native snapshot running after its wait has delivered an exit.
    await process.finish(0)
    try await eventually { try store.container(id).restartPending }
    await first.closeStreams()
    let recovered = Gateway(store: store, runtime: runtime)
    await recovered.reconcile()
    #expect(try store.container(id).restartPending)
    #expect(await runtime.startCount == 1)
    await runtime.stop("teardown-recovery", seconds: 0, signal: nil)
    await runtime.holdProcess(ControlledProcess())
    await recovered.makeRestartDue(id)
    await recovered.reconcile()
    #expect(await runtime.startCount == 2)
    #expect(try !store.container(id).restartPending)
    await recovered.closeStreams()
}

@Test func retryLimitAlsoBoundsFailedNativeStarts() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    await gateway.reconcile()
    let id = try await supervisedContainer(gateway, name: "bounded-starts", policy: "on-failure", retries: 2)
    let process = ControlledProcess()
    await runtime.holdProcess(process)
    try await start(gateway, id)
    await runtime.stop("bounded-starts", seconds: 0, signal: nil)
    await process.finish(1)
    try await eventually { try store.container(id).restartPending }
    await runtime.setStartFailure(true)
    for _ in 0..<2 {
        await gateway.makeRestartDue(id)
        await gateway.reconcile()
    }
    #expect(try store.container(id).restartCount == 2)
    #expect(try !store.container(id).restartPending)
    await gateway.reconcile()
    #expect(await runtime.startCount == 1)
    await gateway.closeStreams()
}

@Test func manualStopCancelsPendingRestartAndStartResetsRetries() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    await gateway.reconcile()
    let id = try await supervisedContainer(gateway, name: "manual-stop", policy: "always")
    let process = ControlledProcess()
    await runtime.holdProcess(process)
    try await start(gateway, id)
    await runtime.stop("manual-stop", seconds: 0, signal: nil)
    await process.finish(0)
    try await eventually { try store.container(id).restartPending }
    #expect(await gateway.handle(try Request(method: "POST", uri: "/containers/\(id)/stop")).status == 204)
    await gateway.makeRestartDue(id)
    await gateway.reconcile()
    #expect(await runtime.startCount == 1)
    #expect(try store.container(id).manuallyStopped)
    await runtime.holdProcess(ControlledProcess())
    try await start(gateway, id)
    #expect(try !store.container(id).manuallyStopped)
    #expect(try store.container(id).restartCount == 0)
    await gateway.closeStreams()
}

@Test func startupRestartPoliciesRespectManualStopsAndOwnership() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let first = Gateway(store: store, runtime: runtime)
    var ids: [String: String] = [:]
    for policy in ["always", "unless-stopped", "on-failure"] {
        let id = try await supervisedContainer(first, name: policy, policy: policy)
        ids[policy] = id
        let process = ControlledProcess()
        await runtime.holdProcess(process)
        try await start(first, id)
        _ = await first.handle(try Request(method: "POST", uri: "/containers/\(id)/stop"))
        await process.finish(1)
        try await eventually { try store.container(id).exitCode == 1 }
    }
    let created = try await supervisedContainer(first, name: "never-started", policy: "always")
    await first.closeStreams()
    await runtime.holdProcess(ControlledProcess())
    let recovered = Gateway(store: store, runtime: runtime)
    await recovered.reconcile()
    for id in ids.values { await recovered.makeRestartDue(id) }
    await recovered.reconcile()
    #expect(await runtime.startCount == 4)
    #expect(try store.container(ids["always"]!).restartCount == 1)
    #expect(try store.container(ids["unless-stopped"]!).manuallyStopped)
    #expect(try !store.container(ids["on-failure"]!).restartPending)
    #expect(try store.container(created).runID == nil)
    await recovered.closeStreams()

    // A stopped replacement with another ownership label is never launched.
    var snapshot = try await runtime.container("always")
    snapshot["status"]["state"] = "stopped"
    snapshot["configuration"]["labels"]["io.dockair.id"] = "foreign"
    await runtime.replaceSnapshot("always", with: snapshot)
    let protected = Gateway(store: store, runtime: runtime)
    await protected.reconcile()
    await protected.makeRestartDue(ids["always"]!)
    await protected.reconcile()
    #expect(await runtime.startCount == 4)
    await protected.closeStreams()
}

@Test func failedNativeRestartBacksOffAndCountsAttempts() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    await gateway.reconcile()
    let id = try await supervisedContainer(gateway, name: "start-failure", policy: "always")
    await runtime.holdProcess(ControlledProcess())
    try await start(gateway, id)
    await gateway.closeStreams()
    await runtime.stop("start-failure", seconds: 0, signal: nil)
    let recovered = Gateway(store: store, runtime: runtime)
    await recovered.reconcile()
    await runtime.setStartFailure(true)
    await recovered.makeRestartDue(id)
    await recovered.reconcile()
    let deadline = await recovered.restartDeadlines[id]
    #expect(deadline != nil && deadline! > Date())
    #expect(try store.container(id).restartCount == 1)
    await runtime.setStartFailure(false)
    await recovered.makeRestartDue(id)
    await recovered.reconcile()
    #expect(try store.container(id).restartCount == 2)
    await recovered.closeStreams()
}

@Test func healthStatusFiltersRecoveryAndStaleResults() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    await runtime.holdProcess(ControlledProcess())
    let health: JSON = ["Test": ["CMD", "probe"], "Interval": 10_000_000, "Retries": 1]
    let id = try await supervisedContainer(
        gateway, name: "health-status", policy: "no", health: health,
        labels: ["image": "wrong-image", "name": "wrong-name", "team": "ci"])
    await runtime.probe(code: 1)
    try await start(gateway, id)
    try await eventually { await gateway.healthStates[id]?.status == "unhealthy" }
    let before = try store.container(id)
    let inspected = await gateway.handle(try Request(method: "GET", uri: "/containers/\(id)/json"))
    #expect(try JSON.decode(inspected.body)["State"]["Health"]["Status"].string == "unhealthy")
    let listed = await gateway.handle(
        try Request(method: "GET", uri: "/containers/json?filters=%7B%22health%22:%5B%22unhealthy%22%5D%7D"))
    #expect(try JSON.decode(listed.body).array.count == 1)
    // Replay the first transition, then follow the same filter through recovery.
    let feed = try await gateway.openEvents(
        try Request(
            method: "GET",
            uri: "/events?since=0&filters=%7B%22event%22:%5B%22health_status%22%5D,%22image%22:%5B%22alpine%22%5D%7D"))
    #expect(feed.replay.map { $0["Action"].string } == ["health_status: unhealthy"])
    try #require(
        await gateway.handle(try Request(method: "POST", uri: "/containers/\(id)/rename?name=recovered-name")).status
            == 204)
    await runtime.probe(code: 0)
    try await eventually { await gateway.healthStates[id]?.status == "healthy" }
    feed.live?.finish()
    var transitions: [JSON] = []
    try await feed.run { transitions.append($0) }
    #expect(transitions.map { $0["Action"].string } == ["health_status: unhealthy", "health_status: healthy"])
    #expect(
        transitions.map { $0["Actor"]["Attributes"] } == [
            ["image": "alpine", "name": "health-status", "team": "ci"],
            ["image": "alpine", "name": "recovered-name", "team": "ci"],
        ])
    await gateway.closeStreams()
    let recovered = Gateway(store: store, runtime: runtime)
    await runtime.probe(code: 1, delay: .seconds(30))
    await recovered.reconcile()
    #expect(await recovered.healthStates[id]?.status == "starting")
    let options = try #require(HealthOptions(before.config))
    await recovered.recordHealth(
        before, runID: "stale", started: before.observedStart, result: ["ExitCode": 0], options: options)
    #expect(await recovered.healthStates[id]?.status == "starting")
    #expect(await recovered.eventHistory.events.filter { $0["Action"].string.hasPrefix("health_status:") }.isEmpty)
    try await eventually { await runtime.executionCount > 2 }
    await recovered.closeStreams()
}
