import Foundation
import Testing

@testable import DockAirCore

extension FixtureRuntime {
    func setExportContent(_ data: Data) { exportContent = data }
}

@Test(.enabled(if: (try? executablePath("node")) != nil && (try? executablePath("docker")) != nil))
func statsExportDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let names = ["running", "stopped"].map { "stats-export-client-" + $0 }
    var runtimeNames: [String] = []
    for (index, name) in names.enumerated() {
        let created = await gateway.handle(
            try Request(
                method: "POST", uri: "/containers/create?name=" + name,
                body: JSON.object(["Image": "alpine:3.22"]).data()))
        try #require(created.status == 201)
        let record = try store.container(name)
        runtimeNames.append(record.runtimeName)
        guard index == 0 else { continue }
        var native = try await runtime.container(record.runtimeName)
        native["status"]["state"] = "running"
        native["configuration"]["resources"] = ["cpus": 2]
        await runtime.replaceSnapshot(record.runtimeName, with: native)
        await runtime.setStats(
            record.runtimeName,
            [
                "id": "native", "memoryUsageBytes": 52_428_800, "memoryLimitBytes": 268_435_456,
                "cpuUsageUsec": 1_500_000, "networkRxBytes": 2048, "networkTxBytes": 1024,
                "blockReadBytes": 4096, "blockWriteBytes": 8192, "numProcesses": 3,
            ])
    }

    let rootfs = directory + "/rootfs"
    try FileManager.default.createDirectory(atPath: rootfs + "/etc", withIntermediateDirectories: true)
    try Data("3.22.0\n".utf8).write(to: URL(fileURLWithPath: rootfs + "/etc/alpine-release"))
    let archive = directory + "/rootfs.tar"
    let tar = try await ProcessRunner(binary: "/usr/bin/tar", environment: [:]).run(
        ["-cf", archive, "-C", rootfs, "etc"], timeout: .seconds(10))
    try #require(tar.code == 0, "\(String(decoding: tar.stderr, as: UTF8.self))")
    await runtime.setExportContent(try Data(contentsOf: URL(fileURLWithPath: archive)))

    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    do {
        let result = try await ProcessRunner(binary: executablePath("node"), environment: environment).run(
            [root + "/scripts/tests/fixtures/stats-export-client.mjs", server.socket] + names + [
                try executablePath("docker"), directory + "/export-scratch",
            ], timeout: .seconds(60))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("stats-export-client-ok"))
        #expect(await runtime.exports == runtimeNames)
        await gateway.closeStreams()
        await server.stop()
    } catch {
        await gateway.closeStreams()
        await server.stop()
        throw error
    }
}
