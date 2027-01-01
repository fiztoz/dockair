import Foundation
import Testing

@testable import DockAirCore

private func ago(_ seconds: Double) -> String {
    Date(timeIntervalSinceNow: -seconds).ISO8601Format(.init(includingFractionalSeconds: true))
}

private func statusText(
    _ state: String, started: String?, observed: String? = nil, exit: Int32? = nil, finished: String? = nil,
    restarting: Bool = false, health: JSON? = nil
) -> String {
    var record = ContainerRecord(
        id: "owner", name: "web", runtimeName: "web", created: "2026-01-01T00:00:00Z", config: [:], platform: "",
        mounts: [])
    record.observedStart = observed ?? started
    record.exitCode = exit
    record.finishedAt = finished
    record.restartPending = restarting
    let native: JSON = [
        "id": "web", "configuration": ["labels": ["io.dockair.id": "owner"]],
        "status": ["state": .string(state), "startedDate": started.map(JSON.string) ?? .null],
    ]
    return containerSummary(record, native, networks: [:], health: health)["Status"].string
}

/// Moby v26.1.0 container/state.go:76, `State.String`.
@Test func containerStatusReportsDurationAndExitCodeLikeMoby() {
    let start = ago(3 * 3600)
    #expect(statusText("running", started: start) == "Up 3 hours")
    #expect(statusText("running", started: start, health: ["Status": "healthy"]) == "Up 3 hours (healthy)")
    #expect(statusText("running", started: start, health: ["Status": "starting"]) == "Up 3 hours (health: starting)")
    #expect(statusText("stopped", started: start, exit: 137, finished: ago(330)) == "Exited (137) 5 minutes ago")
    #expect(
        statusText("stopped", started: start, exit: 1, finished: ago(330), restarting: true)
            == "Restarting (1) 5 minutes ago")
    #expect(statusText("stopped", started: nil) == "Created")
}

@Test func containerStatusNeverInventsAnUnobservedExit() {
    let start = ago(3 * 3600)
    #expect(statusText("stopped", started: start) == "Exited")
    // The saved exit belongs to an earlier run than the one Apple reports.
    #expect(statusText("stopped", started: start, observed: ago(9 * 3600), exit: 0, finished: ago(330)) == "Exited")
}

@Test(
    arguments: [
        (-5, "Less than a second"), (0.9, "Less than a second"), (1, "1 second"), (59, "59 seconds"),
        (60, "About a minute"), (120, "2 minutes"), (3599, "59 minutes"), (3600, "About an hour"), (5400, "2 hours"),
        (47 * 3600, "47 hours"), (48 * 3600, "2 days"), (14 * 86400, "2 weeks"), (60 * 86400, "2 months"),
        (730 * 86400, "2 years"),
    ] as [(Double, String)])
func humanDurationMatchesGoUnits(seconds: Double, expected: String) {
    #expect(humanDuration(seconds) == expected)
}
