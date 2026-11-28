import Foundation
import Testing

@testable import DockAirCore

private func ulimitProject(_ limits: JSON?, enginePod: Bool = false) throws -> ComposeProject {
    var service: JSON = ["image": "alpine", "network_mode": "none"]
    if let limits { service["ulimits"] = limits }
    let model: JSON = ["name": "limits", "services": ["app": service]]
    return try ComposeProject(config: model.data(), enginePodProject: enginePod ? "limits" : nil)
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeUlimitsDecodeBothFormsAndZeroBoundsFromDockerCompose() async throws {
    let compose = ProcessRunner(
        binary: try executablePath("docker-compose"),
        environment: ["DOCKER_CONFIG": "/var/empty", "DOCKER_HOST": "unix:///dev/null/disabled.sock"])
    let input = Pipe()
    defer { try? input.fileHandleForReading.close() }
    try input.fileHandleForWriting.write(
        contentsOf: Data(
            """
            services:
              plausible:
                image: alpine
                ulimits: {nofile: {soft: 65535, hard: 65535}}
              plausible_events_db:
                image: alpine
                ulimits:
                  nofile: {soft: 262144, hard: 262144}
                  nproc: "-1"
                  core: {soft: 0, hard: -1}
                  fsize: 0
            """.utf8))
    try input.fileHandleForWriting.close()
    let data = try await compose.checked(
        ["-p", "limits", "-f", "-", "config", "--format", "json"], stdin: input.fileHandleForReading)
    let services = try ComposeProject(config: data).services
    let app = try #require(services.first { $0.name == "plausible" })
    #expect(try nativeUlimits(app.config["HostConfig"]) == ["nofile=65535:65535"])
    let db = try #require(services.first { $0.name == "plausible_events_db" })
    #expect(
        try nativeUlimits(db.config["HostConfig"]) == [
            "core=0:unlimited", "fsize=0:0", "nofile=262144:262144", "nproc=unlimited:unlimited",
        ])
}

@Test func composeUlimitsValidateBoundsNativeSupportAndPodSupportBeforeCreate() throws {
    #expect(try ulimitProject(nil).services[0].config == ulimitProject([:]).services[0].config)
    for invalid: JSON in [
        [], ["nofile": .null], ["nofile": ["soft": .null]], ["nofile": "unlimited"], ["nofile": true],
        ["nofile": ["soft": -1, "hard": 1]], ["nofile": ["soft": 2, "hard": 1]],
        ["nofile": ["hard": -2]], ["nofile": ["hard": "10"]], ["nofile": ["other": 12]], ["as": 10],
    ] {
        #expect(throws: APIError.self, "\(invalid)") { try ulimitProject(invalid) }
    }
    do {
        _ = try ulimitProject(["nofile": 4096], enginePod: true)
        Issue.record("Engine-managed pod accepted an unenforceable ulimit")
    } catch let error as APIError {
        #expect(error.status == 501 && error.message.contains("ulimits"))
    }
}

@Test func composeUlimitsInspectAndRecreateOnlyForChangedLimits() async throws {
    try await withComposeRecreationFixture { _, _, _, _, socket in
        func up(_ limits: JSON?) async throws -> JSON {
            let engine = try ComposeOrchestrator(project: ulimitProject(limits), socket: socket)
            try await engine.run(.up(wait: true))
            return try await engine.request("/containers/limits-app-1/json")
        }
        let original = try await up(["nofile": 65_535, "core": 0])
        #expect(
            original["HostConfig"]["Ulimits"] == [
                ["Name": "core", "Soft": 0, "Hard": 0], ["Name": "nofile", "Soft": 65_535, "Hard": 65_535],
            ])
        let equivalent = try await up(["core": [:], "nofile": ["soft": 65_535, "hard": 65_535]])
        #expect(equivalent["Id"] == original["Id"])
        let changed = try await up(["core": 0, "nofile": ["soft": 65_535, "hard": 262_144]])
        #expect(changed["Id"] != original["Id"])
        #expect(try nativeUlimits(changed["HostConfig"]) == ["core=0:0", "nofile=65535:262144"])
        let removed = try await up(nil)
        #expect(removed["Id"] != changed["Id"] && removed["HostConfig"]["Ulimits"] == .null)
    }
}
