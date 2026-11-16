import Foundation
import Testing

@testable import DockAirCore

private func entryCommands(_ runtime: FixtureRuntime) async -> [[String]] {
    await runtime.archiveRequests.map { $0["Cmd"].strings }.filter { $0[3] == "dockair-archive-entry" }
        .map { Array($0.dropFirst(4)) }
}

/// Images without tar, such as UBI-minimal ones (testcontainers-go's Kafka module copies its
/// starter script into one), receive uploads one entry at a time.
@Test func archiveUploadWithoutTarWritesEachStagedEntry() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, runtime) = try await archiveFixture(directory)
    await runtime.archiveResult("preflight", data: Data("entries\n".utf8))
    await runtime.archiveResult("entry")
    let body =
        tarEntryWithMode(name: "conf/", content: "", type: 53, mode: "0000750", end: false)
        + tarEntryWithMode(name: "conf/app.properties", content: "x=1", type: 48, mode: "0000640", end: false)
        + tarEntryWithMode(name: "deep/nested/run.sh", content: "#!/bin/sh\n", type: 48, mode: "0000755")
    let response = await gateway.handle(
        try Request(method: "PUT", uri: "/containers/archive/archive?path=/tmp", body: body))
    #expect(response.status == 200, "\(String(decoding: response.body, as: UTF8.self))")
    let commands = await entryCommands(runtime)
    // Staged parents the archive did not list are created by the entry script itself.
    #expect(
        commands.map { $0.prefix(4) }.sorted { $0[2] < $1[2] } == [
            ["/tmp", "d", "./conf", "750"], ["/tmp", "f", "./conf/app.properties", "640"],
            ["/tmp", "f", "./deep/nested/run.sh", "755"],
        ])
    let parent = try #require(commands.firstIndex { $0[2] == "./conf" })
    let child = try #require(commands.firstIndex { $0[2] == "./conf/app.properties" })
    #expect(parent < child)
    let requests = await runtime.archiveRequests
    #expect(!requests.contains { $0["Cmd"].strings[3] == "dockair-archive-import" })
    // Only files receive stdin.
    let stdin = requests.filter { $0["Cmd"].strings[3] == "dockair-archive-entry" }.map { $0["OpenStdin"].bool }
    #expect(stdin.filter { $0 }.count == 2 && stdin.count == 3)
    let uploads = await runtime.archiveUploads.map { String(decoding: $0, as: UTF8.self) }
    #expect(uploads.contains("x=1") && uploads.contains("#!/bin/sh\n"))

    let owned = await gateway.handle(
        try Request(method: "PUT", uri: "/containers/archive/archive?path=/tmp&copyUIDGID=1", body: body))
    #expect(owned.status == 501)
    #expect(await entryCommands(runtime).count == 3)
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func archiveUploadWithoutTarDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, runtime) = try await archiveFixture(directory + "/state")
    await runtime.archiveResult("preflight", data: Data("entries\n".utf8))
    await runtime.archiveResult("entry")
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        let source = directory + "/starter.sh"
        try Data("#!/bin/bash\n".utf8).write(to: URL(fileURLWithPath: source))
        chmod(source, 0o755)
        let copied = try await docker.run(["cp", source, "archive:/tmp/"])
        #expect(copied.code == 0, "\(String(decoding: copied.stderr, as: UTF8.self))")
        let commands = await entryCommands(runtime).map { Array($0.prefix(4)) }
        #expect(commands == [["/tmp/", "f", "./starter.sh", "755"]])
        #expect(await runtime.archiveUploads.last == Data("#!/bin/bash\n".utf8))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
