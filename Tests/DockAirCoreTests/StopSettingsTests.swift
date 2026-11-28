import Foundation
import Testing

@testable import DockAirCore

@Test func composeStopSettingsPreserveZeroAndUseEngineBounds() throws {
    func configuration(_ settings: [String: JSON]) throws -> JSON {
        var service: JSON = ["image": "alpine:3.22", "network_mode": "none"]
        for (key, value) in settings { service[key] = value }
        let project: JSON = ["name": "shutdown", "services": ["worker": service]]
        return try #require(ComposeProject(config: project.data()).services.first).config
    }
    let defaults = try configuration([:])
    #expect(defaults["StopSignal"] == .null && defaults["StopTimeout"] == .null)
    for (duration, seconds) in [("0s", 0), ("900ms", 0), ("1m2.9s", 62), ("1h", 3600)] {
        let actual = try configuration(["stop_signal": "SIGQUIT", "stop_grace_period": .string(duration)])
        #expect(actual["StopSignal"] == "SIGQUIT" && actual["StopTimeout"].int == Int64(seconds))
    }
    for settings: [String: JSON] in [
        ["stop_signal": "SIG_INVALID"], ["stop_grace_period": "tomorrow"], ["stop_grace_period": "-2s"],
        ["stop_grace_period": "1h1s"], ["stop_grace_period": 1],
    ] {
        #expect(throws: APIError.self) { try configuration(settings) }
    }
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func stopSignalAndTimeoutDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    func call(_ arguments: [String]) async throws -> String {
        let result = try await docker.run(arguments)
        try #require(result.code == 0, "\(arguments): \(String(decoding: result.stderr, as: UTF8.self))")
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func failure(_ arguments: [String]) async throws -> String {
        let result = try await docker.run(arguments)
        #expect(result.code != 0, "\(arguments)")
        return String(decoding: result.stderr, as: UTF8.self)
    }
    do {
        let id = try await call([
            "create", "--name", "graceful", "--stop-signal", "SIGINT", "--stop-timeout", "5", "alpine:3.22", "sleep",
            "300",
        ])
        #expect(
            try await call(["inspect", "--format", "{{.Config.StopSignal}} {{.Config.StopTimeout}}", id]) == "SIGINT 5")
        let native = try #require(await runtime.lastRecord?.runtimeName)
        #expect(await runtime.records[native]?["configuration"]["stopSignal"] == "SIGINT")
        _ = try await call(["start", id])
        // Without -t the container's StopTimeout applies; the signal is left to Apple's stored one.
        _ = try await call(["stop", id])
        _ = try await call(["start", id])
        _ = try await call(["stop", "-t", "2", id])
        _ = try await call(["start", id])
        _ = try await call(["restart", id])
        #expect(
            await runtime.stopCalls == [
                .init(name: native, seconds: 5, signal: nil), .init(name: native, seconds: 2, signal: nil),
                .init(name: native, seconds: 5, signal: nil),
            ])

        // Without StopSignal, inspect reports the image's, as Moby's merge does; StopTimeout stays unset.
        await runtime.setImageStopSignal("SIGQUIT")
        let plain = try await call(["create", "alpine:3.22", "sleep", "300"])
        #expect(
            try await call(["inspect", "--format", "{{.Config.StopSignal}} {{.Config.StopTimeout}}", plain])
                == "SIGQUIT <nil>")
        _ = try await call(["start", plain])
        _ = try await call(["stop", plain])
        #expect(await runtime.stopCalls.last?.seconds == 10)

        #expect(
            try await failure(["create", "--stop-signal", "SIGFOO", "alpine:3.22"]).contains("invalid signal: SIGFOO"))
        #expect(
            try await failure(["create", "--stop-timeout", "-1", "alpine:3.22"]).contains(
                "stop timeouts outside 0–3600"))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test func stopSettingsFollowMobyAndApplesSignalSpellings() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    func create(_ fields: String) async throws -> Response {
        try await gateway.handle(
            Request(method: "POST", uri: "/containers/create", body: Data(#"{"Image":"alpine:3.22"\#(fields)}"#.utf8)))
    }
    for signal in ["SIGTERM", "term", "sigusr1", "15", "RTMIN+1"] {
        let response = try await create(#","StopSignal":"\#(signal)""#)
        #expect(response.status == 201, "\(signal): \(String(decoding: response.body, as: UTF8.self))")
    }
    for signal in ["0", "SIGFOO", "999"] {
        let response = try await create(#","StopSignal":"\#(signal)""#)
        #expect(response.status == 400, "\(signal)")
        #expect(String(decoding: response.body, as: UTF8.self).contains("invalid signal: \(signal)"))
    }
    for timeout in [0, 3600] {
        #expect(try await create(#","StopTimeout":\#(timeout)"#).status == 201)
    }
    for timeout in [-1, 3601] {
        #expect(try await create(#","StopTimeout":\#(timeout)"#).status == 501)
    }
    #expect(try await create(#","StopTimeout":"5""#).status == 400)
}
