import Foundation
import Testing

@testable import DockAirCore

private struct StatsFixture: Sendable {
    let directory: String
    let store: Store
    let runtime: FixtureRuntime
    let gateway: Gateway

    func container(_ name: String, state: String = "running", cpus: Int64 = 2) async throws -> ContainerRecord {
        let response = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=" + name,
                body: JSON.object(["Image": "alpine:3.22"]).data()))
        try #require(response.status == 201)
        let record = try store.container(name)
        var native = try await runtime.container(record.runtimeName)
        native["status"]["state"] = .string(state)
        native["configuration"]["resources"] = ["cpus": .integer(cpus)]
        await runtime.replaceSnapshot(record.runtimeName, with: native)
        return record
    }

    func get(_ path: String) async throws -> Response {
        await gateway.handle(try Request(method: "GET", uri: path))
    }
}

private func withStatsFixture(_ body: (StatsFixture) async throws -> Void) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory + "/state")
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: store, runtime: runtime)
    await gateway.reconcile()
    do {
        try await body(StatsFixture(directory: directory, store: store, runtime: runtime, gateway: gateway))
        await gateway.closeStreams()
    } catch {
        await gateway.closeStreams()
        throw error
    }
}

private let statsSample: JSON = [
    "id": "native", "memoryUsageBytes": 52_428_800, "memoryLimitBytes": 268_435_456, "cpuUsageUsec": 1_500_000,
    "networkRxBytes": 2048, "networkTxBytes": 1024, "blockReadBytes": 4096, "blockWriteBytes": 8192,
    "numProcesses": 3,
]

/// Docker CLI 29's Linux CPU formula, applied to two frames.
private func cliCPUPercent(_ frame: JSON) -> Double {
    let cpuDelta = Double(
        frame["cpu_stats"]["cpu_usage"]["total_usage"].int - frame["precpu_stats"]["cpu_usage"]["total_usage"].int)
    let systemDelta = Double(frame["cpu_stats"]["system_cpu_usage"].int - frame["precpu_stats"]["system_cpu_usage"].int)
    guard cpuDelta > 0, systemDelta > 0 else { return 0 }
    return cpuDelta / systemDelta * Double(frame["cpu_stats"]["online_cpus"].int) * 100
}

@Test func dockerStatsMapsAppleSampleAndCPUPercentIsPerVCPU() throws {
    let record = ContainerRecord(
        id: "abc", name: "web", runtimeName: "web", created: "", config: [:], platform: "linux/arm64", mounts: [])
    let first = dockerStats(statsSample, record: record, cpus: 2, uptime: 10_000_000_000, read: Date())
    var later = statsSample
    // 0.5s of guest CPU over 1s of wall time is half of one vCPU.
    later["cpuUsageUsec"] = 2_000_000
    var second = dockerStats(later, record: record, cpus: 2, uptime: 11_000_000_000, read: Date())
    second["precpu_stats"] = first["cpu_stats"]
    #expect(abs(cliCPUPercent(second) - 50) < 0.001)
    #expect(first["name"] == "/web")
    #expect(first["id"] == "abc")
    #expect(first["cpu_stats"]["cpu_usage"]["total_usage"] == .integer(1_500_000_000))
    #expect(first["cpu_stats"]["online_cpus"] == 2)
    #expect(first["memory_stats"]["usage"] == 52_428_800)
    #expect(first["memory_stats"]["limit"] == 268_435_456)
    #expect(first["pids_stats"]["current"] == 3)
    #expect(first["networks"]["eth0"]["rx_bytes"] == 2048)
    #expect(first["networks"]["eth0"]["tx_bytes"] == 1024)
    #expect(
        first["blkio_stats"]["io_service_bytes_recursive"].array.map { [$0["op"].string, String($0["value"].int)] }
            == [["read", "4096"], ["write", "8192"]])
    var unknown = statsSample
    unknown["networkRxBytes"] = .null
    unknown["networkTxBytes"] = .null
    unknown["memoryUsageBytes"] = .null
    let sparse = dockerStats(unknown, record: record, cpus: 1, uptime: 1, read: Date())
    #expect(sparse["networks"] == .null)
    #expect(sparse["memory_stats"]["usage"] == 0)
}

@Test func statsNoStreamPrimesCPUAndOneShotDoesNot() async throws {
    try await withStatsFixture { f in
        let record = try await f.container("busy")
        await f.runtime.setStats(record.runtimeName, statsSample)
        let started = ContinuousClock.now
        let primed = try await f.get("/v1.45/containers/busy/stats?stream=false")
        #expect(primed.status == 200)
        #expect(ContinuousClock.now - started >= .milliseconds(900))
        let frame = try JSON.decode(primed.body)
        #expect(frame["precpu_stats"]["system_cpu_usage"].int > 0)
        #expect(frame["preread"] != zeroStatsTime)
        #expect(await f.runtime.statsCalls == 2)

        let single = try JSON.decode(try await f.get("/containers/busy/stats?stream=0&one-shot=1").body)
        #expect(single["precpu_stats"] == emptyCPUStats)
        #expect(single["memory_stats"]["usage"] == 52_428_800)
        #expect(await f.runtime.statsCalls == 3)
    }
}

@Test(arguments: ["stopped", "unowned"])
func statsForNonRunningOrUnownedContainersAreEmpty(state: String) async throws {
    try await withStatsFixture { f in
        let record = try await f.container("idle", state: state == "unowned" ? "running" : state)
        if state == "unowned" {
            var native = try await f.runtime.container(record.runtimeName)
            native["configuration"]["labels"]["io.dockair.id"] = "replaced"
            await f.runtime.replaceSnapshot(record.runtimeName, with: native)
        }
        let response = try await f.get("/containers/idle/stats?stream=false")
        #expect(response.status == 200)
        #expect(try JSON.decode(response.body) == emptyStats(record))
        #expect(await f.runtime.statsCalls == 0)
    }
}

@Test func statsValidatesOptionsAndSurfacesNativeFailures() async throws {
    try await withStatsFixture { f in
        _ = try await f.container("broken")
        #expect(try await f.get("/containers/broken/stats?stream=true&one-shot=true").status == 400)
        #expect(try await f.get("/containers/broken/stats?stream=1&stream=0").status == 400)
        #expect(try await f.get("/containers/missing/stats?stream=false").status == 404)
        // No sample configured: the fixture fails like an unreachable sandbox.
        #expect(try await f.get("/containers/broken/stats?stream=false&one-shot=true").status == 502)
    }
}

@Test func statsStreamsFramesOverTheSocketUntilTheClientLeaves() async throws {
    try await withStatsFixture { f in
        let record = try await f.container("streamed")
        await f.runtime.setStats(record.runtimeName, statsSample)
        let server = try await GatewayServer.start(gateway: f.gateway, socket: f.directory + "/docker.sock")
        do {
            // curl stops after --max-time; two seconds yields at least two frames.
            let result = try await ProcessRunner(binary: "/usr/bin/curl").run(
                [
                    "--silent", "--no-buffer", "--max-time", "2.5", "--unix-socket", server.socket,
                    "http://localhost/v1.45/containers/streamed/stats",
                ], timeout: .seconds(10))
            let frames = String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map {
                try? JSON.decode(Data($0.utf8))
            }
            #expect(frames.count >= 2)
            #expect(frames.allSatisfy { $0?["id"].string == record.id })
            #expect(frames.dropFirst().allSatisfy { $0?["precpu_stats"]["system_cpu_usage"].int ?? 0 > 0 })
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }
}

@Test(arguments: ["running", "stopped"])
func exportStreamsTheNativeRootfsArchive(state: String) async throws {
    try await withStatsFixture { f in
        let record = try await f.container("exported", state: state)
        do {
            let staged = try await f.get("/containers/exported/export")
            #expect(staged.stream != nil)
            #expect(await f.gateway.eventHistory.events.filter { $0["Action"] == "export" }.isEmpty)
        }
        let server = try await GatewayServer.start(gateway: f.gateway, socket: f.directory + "/docker.sock")
        do {
            let result = try await ProcessRunner(binary: "/usr/bin/curl").run(
                [
                    "--silent", "--show-error", "--fail", "--unix-socket", server.socket,
                    "http://localhost/v1.45/containers/exported/export",
                ], timeout: .seconds(10))
            #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
            #expect(String(decoding: result.stdout, as: UTF8.self) == "fixture-rootfs-tar")
            #expect(await f.runtime.exports == [record.runtimeName, record.runtimeName])
            let events = await f.gateway.eventHistory.events.filter { $0["Action"] == "export" }
            #expect(
                events.map { $0["Actor"] } == [
                    ["ID": .string(record.id), "Attributes": ["name": "exported", "image": "alpine:3.22"]]
                ])
            // The staging workspace is released after the response.
            try await eventually {
                ((try? FileManager.default.contentsOfDirectory(atPath: f.directory + "/state")) ?? []).allSatisfy {
                    !$0.hasPrefix("archive-")
                }
            }
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }
}

@Test func exportRejectsUnownedTransitionalAndFailedContainersBeforeStreaming() async throws {
    try await withStatsFixture { f in
        let unowned = try await f.container("unowned")
        var native = try await f.runtime.container(unowned.runtimeName)
        native["configuration"]["labels"]["io.dockair.id"] = "replaced"
        await f.runtime.replaceSnapshot(unowned.runtimeName, with: native)
        #expect(try await f.get("/containers/unowned/export").status == 409)

        _ = try await f.container("stopping", state: "stopping")
        #expect(try await f.get("/containers/stopping/export").status == 409)

        let failing = try await f.container("failing")
        await f.runtime.failDelete(failing.runtimeName)
        #expect(try await f.get("/containers/failing/export").status == 502)
        #expect(try await f.get("/containers/missing/export").status == 404)
        #expect(await f.runtime.exports.isEmpty)
    }
}

@Test func exportRetriesThroughTheStoppedPathWhenTheGuestExitsMidSnapshot() async throws {
    try await withStatsFixture { f in
        // A stopped container's failure is deterministic and is not retried.
        let stopped = try await f.container("broken-stopped", state: "stopped")
        await f.runtime.stopDuringNextExport(stopped.runtimeName)
        #expect(try await f.get("/containers/broken-stopped/export").status == 500)
        #expect(await f.runtime.exports.isEmpty)
        let record = try await f.container("exiting", state: "running")
        await f.runtime.stopDuringNextExport(record.runtimeName)
        let server = try await GatewayServer.start(gateway: f.gateway, socket: f.directory + "/docker.sock")
        do {
            let result = try await ProcessRunner(binary: "/usr/bin/curl").run(
                [
                    "--silent", "--show-error", "--fail", "--unix-socket", server.socket,
                    "http://localhost/v1.45/containers/exiting/export",
                ], timeout: .seconds(10))
            #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
            #expect(String(decoding: result.stdout, as: UTF8.self) == "fixture-rootfs-tar")
            #expect(await f.runtime.exports == [record.runtimeName])
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
    }
}
