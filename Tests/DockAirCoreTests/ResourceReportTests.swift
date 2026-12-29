import Foundation
import Testing

@testable import DockAirCore

private let resourcePath = "/dockair/resources"

@Test func resourceReportDistinguishesZeroUnknownAndForeign() async throws {
    try await withContainerSizeFixture { fixture in
        let runtime = fixture.runtime
        let stopped = try await fixture.create("stopped")
        let live = try await fixture.create("active")
        let foreign = try await fixture.create("foreign")
        var snapshot = try await runtime.container(foreign.runtimeName)
        snapshot["configuration"]["labels"]["io.dockair.id"] = "replacement"
        await runtime.replaceSnapshot(foreign.runtimeName, with: snapshot)
        _ = try await runtime.start(live.runtimeName)
        await runtime.setStats(live.runtimeName, ["memoryUsageBytes": 0, "memoryLimitBytes": 268_435_456])
        await runtime.setContainerSize(stopped.runtimeName, 0)
        let rows = try await fixture.get(resourcePath)["containers"].array
        try #require(rows.count == 3)
        #expect(rows.map { $0["name"].string } == ["active", "foreign", "stopped"])
        let active: JSON = [
            "name": "active", "id": .string(live.id), "state": "running", "memoryUsageBytes": 0,
            "memoryLimitBytes": 268_435_456, "diskBytes": .null,
        ]
        #expect(rows[0] == active)
        #expect(rows[1]["state"] == "unverified")
        #expect(rows[1]["diskBytes"] == .null)
        #expect(rows[2]["memoryUsageBytes"] == .null)
        #expect(rows[2]["diskBytes"] == 0)
        #expect(await runtime.containerSizeQueries == [live.runtimeName, stopped.runtimeName])
        #expect(await runtime.statsCalls == 1)
        await runtime.failInventory(.containers)
        let response = await fixture.gateway.handle(try Request(method: "GET", uri: resourcePath))
        #expect(response.status == 503)
    }
}

@Test func resourceReportRetainsDiskWhenGuestStatsFail() async throws {
    try await withContainerSizeFixture { fixture in
        let record = try await fixture.create("partial")
        _ = try await fixture.runtime.start(record.runtimeName)
        await fixture.runtime.setContainerSize(record.runtimeName, 2048)
        let rows = try await fixture.get(resourcePath)["containers"].array
        let row = try #require(rows.first)
        #expect(row["state"] == "running")
        #expect(row["memoryUsageBytes"] == .null && row["memoryLimitBytes"] == .null)
        #expect(row["diskBytes"] == 2048)
        #expect(await fixture.runtime.statsCalls == 1)
        let bad = try Request(method: "GET", uri: resourcePath + "?all=1")
        #expect(await fixture.gateway.handle(bad).status == 501)
    }
}

@Test func resourceReportDiscardsReplacedSample() async throws {
    try await withContainerSizeFixture { fixture in
        let runtime = fixture.runtime
        let record = try await fixture.create("changing")
        _ = try await runtime.start(record.runtimeName)
        await runtime.setStats(record.runtimeName, ["memoryUsageBytes": 1024])
        await runtime.setContainerSize(record.runtimeName, 2048)
        await runtime.pauseContainerSize()
        let report = Task { try await fixture.get(resourcePath) }
        do {
            try await eventually { await runtime.containerSizePending }
        } catch {
            report.cancel()
            await runtime.releaseContainerSize()
            throw error
        }
        var snapshot = try await runtime.container(record.runtimeName)
        snapshot["configuration"]["labels"]["io.dockair.id"] = "replacement"
        await runtime.replaceSnapshot(record.runtimeName, with: snapshot)
        await runtime.releaseContainerSize()
        let result = try await report.value
        let row = try #require(result["containers"].array.first)
        #expect(row["state"] == "unverified")
        #expect(row["diskBytes"] == .null)
        #expect(row["memoryUsageBytes"] == .null)
    }
}
