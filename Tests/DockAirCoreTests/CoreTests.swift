import ContainerPersistence
import Darwin
import Foundation
import Testing

@testable import DockAirCore

func temporaryDirectory() throws -> String {
    let path = "/private/tmp/dockair-test-" + newID().prefix(12)
    try privateDirectory(String(path))
    return String(path)
}

/// Pull only when missing: refreshing a shared tag would move it under
/// concurrently running native tests whenever upstream republishes it.
func ensureNativeImage(_ runtime: NativeRuntime, _ reference: String, platform: String = "linux/arm64")
    async throws
{
    if (try? await runtime.image(reference)) == nil { try await runtime.pull(reference, platform: platform) }
}

@Test func jsonPreservesLargeIntegers() throws {
    let value: JSON = ["NanoCpus": 9_007_199_254_740_993, "empty": nil, "boolean": true]
    #expect(try JSON.decode(value.data()) == value)
}

@Test func runtimeImagePinsMatchSDKDefaults() {
    let defaults = ContainerSystemConfig()
    #expect(defaults.vminit.image == pinnedVminitImage)
    #expect(defaults.build.image == pinnedBuilderImage)
}

@Test func verifiesActualRuntimeVersionFormat() {
    #expect(compatibleRuntimeVersion("1.8.0"))
    #expect(compatibleRuntimeVersion("1.8.12"))
    #expect(compatibleRuntimeVersion("container-apiserver version 1.8.0 (build: release, commit: 762220b)"))
    for unsupported in ["1.7.1", "1.9.0", "1.80.1", "1.8", "1.8.0-rc.1", "1.8.0.1"] {
        #expect(!compatibleRuntimeVersion(unsupported))
    }
}

@Test func rejectsUnimplementedResourceAndSecuritySemantics() throws {
    var config: JSON = [
        "Image": "alpine:3.22",
        "HostConfig": ["ConsoleSize": [0, 0], "MemorySwappiness": -1, "NanoCpus": 1_000_000_000],
    ]
    try validateCreate(config)
    let cases: [JSON] = [
        ["MemorySwappiness": 0], ["NanoCpus": 500_000_000],
        ["SecurityOpt": ["seccomp={}"]], ["Memory": "256m"], ["NanoCPUs": 1_000_000_000],
        ["Mounts": [["Type": "volume", "Target": "/data", "Consistency": "cached"]]],
        ["RestartPolicy": ["Name": "invalid"]], ["PortBindings": ["80/tcp": [["HostPort": "1-10"]]]],
    ]
    for host in cases {
        config["HostConfig"] = host
        #expect(throws: (any Error).self) { try validateCreate(config) }
    }
    config = ["Image": "alpine:3.22", "NetworkingConfig": ["EndpointsConfig": ["bridge": ["Aliases": ["web"]]]]]
    try validateCreate(config)
    #expect(throws: (any Error).self) { try resolveContainerNetwork(&config, networks: [:]) }
    // A bare name unsets the variable, as in Moby; it is never filled in from the host.
    config = ["Image": "alpine:3.22", "Env": ["HOST_SECRET"]]
    try validateCreate(config)
}

@Test func dockerCommandDefaultsAndEntrypointReset() throws {
    let image: JSON = ["Entrypoint": ["echo", "inherited"], "Cmd": ["default"]]
    let cases: [(JSON, [String])] = [
        ([:], ["echo", "inherited", "default"]),
        (["Cmd": ["argument"]], ["echo", "inherited", "argument"]),
        (["Entrypoint": ["printf", "%s"]], ["printf", "%s"]),
        (["Entrypoint": [], "Cmd": []], ["default"]),
        (["Entrypoint": [""], "Cmd": ["date"]], ["date"]),
    ]
    for (input, expected) in cases {
        var config = input
        try mergeProcessDefaults(&config, image: image)
        #expect(config["Entrypoint"].strings + config["Cmd"].strings == expected)
    }
    var empty: JSON = ["Entrypoint": [""]]
    #expect(throws: (any Error).self) { try mergeProcessDefaults(&empty, image: image) }
}

@Test func detachedCreateAcceptsTerminalDimensions() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    let config: JSON = [
        "Image": "alpine:3.22", "Tty": false, "ConsoleSize": [32, 120],
        "HostConfig": ["ConsoleSize": [32, 120], "NetworkMode": "none"],
    ]
    let response = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=terminal-metadata", body: config.data()))
    #expect(response.status == 201)
    #expect(await runtime.createCount == 1)
    var interactive = config
    interactive["Tty"] = true
    try validateCreate(interactive)
    for size: JSON in [[1], [-1, 80], ["24", "80"], [true, false]] {
        var malformed = config
        malformed["HostConfig"]["ConsoleSize"] = size
        #expect(throws: (any Error).self) { try validateCreate(malformed) }
    }
}

@Test func translatesExplicitPublishedPorts() throws {
    let host: JSON = ["PortBindings": ["80/tcp": [["HostIp": "127.0.0.1", "HostPort": "8080"]]]]
    #expect(try publishedPorts(host) == ["127.0.0.1:8080:80/tcp"])
}

@Test func storeTransactionsAndLocking() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    do {
        let store = try Store(directory: directory)
        #expect(throws: (any Error).self) { _ = try Store(directory: directory) }
        try store.update { $0.volumes["test"] = ["Name": "test"] }
        #expect(throws: (any Error).self) {
            try store.update {
                $0.volumes["discard"] = [:]
                throw APIError(400, "abort")
            }
        }
        #expect(store.snapshot().volumes["discard"] == nil)
    }
    let reopened = try Store(directory: directory)
    #expect(reopened.snapshot().volumes["test"]?["Name"].string == "test")
}

@Test func corruptStateIsPreserved() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let path = URL(fileURLWithPath: directory + "/state.json")
    let data = Data("{broken".utf8)
    try data.write(to: path)
    #expect(throws: (any Error).self) { _ = try Store(directory: directory) }
    #expect(try Data(contentsOf: path) == data)
}

@Test func readsPrototypeStateWithNullMounts() throws {
    let value: JSON = [
        "Schema": 1, "Volumes": [:], "Networks": [:],
        "Containers": [
            "test": [
                "ID": "test", "Name": "existing", "RuntimeName": "existing", "Created": "2026-09-08T00:00:00.123Z",
                "Config": ["Image": "alpine:3.22"], "Mounts": nil, "Platform": "",
            ]
        ],
    ]
    let snapshot = try JSONDecoder().decode(Snapshot.self, from: value.data())
    #expect(snapshot.containers["test"]?.mounts.isEmpty == true)
    #expect(snapshot.containers["test"]?.exitCode == nil)
}

@Test func missingDaemonSocketReturnsAnError() async {
    await #expect(throws: (any Error).self) {
        _ = try await requestDaemon(socket: "/private/tmp/dockair-absent-" + newID().prefix(12))
    }
}

@Test func volumesProtectSharedDataAndRollback() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let store = try Store(directory: directory)
    let (volume, _) = try store.createVolume(name: "shared")
    let config: JSON = ["HostConfig": ["Mounts": [["Type": "volume", "Source": "shared", "Target": "/data"]]]]
    let (mounts, created) = try store.resolveMounts(config)
    #expect(created.isEmpty)
    #expect(mounts.first?.source == volume["Mountpoint"].string)
    let record = ContainerRecord(
        id: newID(), name: "writer", runtimeName: "writer", created: nowString(), config: config, platform: "",
        mounts: mounts)
    try store.update { $0.containers[record.id] = record }
    #expect(throws: (any Error).self) { try store.removeVolume("shared") }
    #expect(throws: (any Error).self) { _ = try store.createVolume(name: "SHARED") }
    let invalid: JSON = [
        "HostConfig": [
            "Mounts": [
                ["Type": "volume", "Source": "rollback", "Target": "/data"],
                ["Type": "bind", "Source": "/does-not-exist-dockair", "Target": "/other"],
            ]
        ]
    ]
    #expect(throws: (any Error).self) { _ = try store.resolveMounts(invalid) }
    #expect(store.snapshot().volumes["rollback"] == nil)
    try store.update { $0.containers.removeValue(forKey: record.id) }
    try store.removeVolume("shared")
}

@Test func socketRefusesFilesAndSymlinks() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let path = directory + "/docker.sock"
    try Data("preserve".utf8).write(to: URL(fileURLWithPath: path))
    #expect(throws: (any Error).self) { try prepareSocket(path) }
    #expect(try String(contentsOfFile: path, encoding: .utf8) == "preserve")
    try FileManager.default.removeItem(atPath: path)
    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: directory + "/missing")
    #expect(throws: (any Error).self) { try prepareSocket(path) }
}

@Test func tarRejectsTraversalLinksDuplicatesAndOversize() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    for name in ["../escape", "/../escape", "dir/../../escape", "dir\\escape"] {
        #expect(throws: (any Error).self) { try extractBuild(tarEntry(name: name, content: "x"), to: directory) }
    }
    #expect(throws: (any Error).self) { try extractBuild(tarEntry(name: "link", content: "", type: 50), to: directory) }
    #expect(throws: (any Error).self) {
        try extractBuild(
            tarEntry(name: "large", content: String(repeating: "x", count: 1024)), to: directory, limit: 100)
    }
    let duplicate = tarEntry(name: "same", content: "first", end: false) + tarEntry(name: "same", content: "second")
    #expect(throws: (any Error).self) { try extractBuild(duplicate, to: directory) }
    #expect(try String(contentsOfFile: directory + "/same", encoding: .utf8) == "first")
    try extractBuild(tarEntry(name: "nested/Dockerfile", content: "FROM scratch\n"), to: directory)
    #expect(try String(contentsOfFile: directory + "/nested/Dockerfile", encoding: .utf8) == "FROM scratch\n")
}

/// Moby joins every entry name under the destination (`filepath.Join` in pkg/archive's `Unpack`).
/// Python's tarfile keeps the slash of `TarInfo("/usr/share/proof.txt")`, which is how
/// Testcontainers for Python names what it copies in.
@Test func tarEntriesWithAbsoluteNamesStayInsideTheDestination() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let staged = directory + "/staged"
    try privateDirectory(staged)
    try extractBuild(
        tarEntry(name: "/usr/share/proof.txt", content: "inside", end: false)
            + tarEntry(name: "//tmp/twice", content: "also"), to: staged)
    #expect(try String(contentsOfFile: staged + "/usr/share/proof.txt", encoding: .utf8) == "inside")
    #expect(try String(contentsOfFile: staged + "/tmp/twice", encoding: .utf8) == "also")
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory) == ["staged"])
}

/// Go's tar reader, and so Moby, takes an archive that stops on an entry boundary as complete.
/// Testcontainers for Python's Kafka module uploads one before tarfile has written the
/// end-of-archive blocks.
@Test func tarWithoutEndOfArchiveBlocksIsComplete() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    try extractBuild(tarEntry(name: "tc-start.sh", content: "echo started\n", end: false), to: directory)
    #expect(try String(contentsOfFile: directory + "/tc-start.sh", encoding: .utf8) == "echo started\n")
    // 600 bytes of content are padded to 1,024, so the whole entry is 1,536 bytes.
    let entry = tarEntry(name: "cut", content: String(repeating: "x", count: 600), end: false)
    let truncated = [
        Data(), entry.prefix(512), entry.prefix(700), entry.prefix(1500), entry + Data(repeating: 0, count: 100),
    ]
    for body in truncated {
        #expect(throws: APIError.self, "\(body.count) bytes") { try extractBuild(body, to: directory) }
    }
}

@Test func logTailUsesLineBoundaries() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    for contents in ["one\ntwo\nthree\n", "one\ntwo\nthree"] {
        let path = directory + "/logs"
        try Data(contents.utf8).write(to: URL(fileURLWithPath: path))
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try seekTail(handle, lines: 2)
        #expect(String(decoding: try handle.readToEnd() ?? Data(), as: UTF8.self) == contents.dropFirst(4))
        try seekTail(handle, lines: 0)
        #expect(try handle.readToEnd()?.isEmpty != false)
        try seekTail(handle, lines: 1, snapshotEnd: 8)
        #expect(try handle.offset() == 4)
        try seekTail(handle, lines: 0, snapshotEnd: 8)
        #expect(try handle.offset() == 8)
    }
}

@Test func unixHTTPNegotiatesWithDocker() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: FixtureRuntime())
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    do {
        let response = try await requestDaemon(socket: server.socket, path: "/_ping")
        #expect(response.status == 200)
        #expect(String(decoding: response.body, as: UTF8.self) == "OK")
        #expect(throws: (any Error).self) { try prepareSocket(server.socket) }
        var info = stat()
        #expect(lstat(server.socket, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        if let docker = try? executablePath("docker") {
            let result = try await ProcessRunner(binary: docker).run([
                "--host", "unix://" + server.socket, "version", "--format", "{{.Server.APIVersion}}",
            ])
            #expect(result.code == 0)
            #expect(
                String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    == dockerAPIVersion)
            // The CLI parses `--device` only once the ping's OSType header names the daemon OS.
            let device = try await ProcessRunner(binary: docker).run([
                "--host", "unix://" + server.socket, "create", "--device", "/dev/fuse", "alpine:3.22", "true",
            ])
            let stderr = String(decoding: device.stderr, as: UTF8.self)
            #expect(device.code != 0)
            #expect(!stderr.contains("unknown server OS"), "\(stderr)")
            #expect(stderr.contains("Error response from daemon"), "\(stderr)")
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test func concurrentCreateIsSerializedAndUnknownFieldsFailBeforeRuntime() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory)
    let gateway = Gateway(store: store, runtime: runtime)
    let invalidRequest = try Request(
        method: "POST", uri: "/containers/create?name=unsafe",
        body: JSON.object(["Image": "alpine:3.22", "HostConfig": ["CgroupParent": "custom"]]).data())
    #expect(await gateway.handle(invalidRequest).status == 501)
    #expect(await runtime.createCount == 0)
    let request = try Request(
        method: "POST", uri: "/v1.45/containers/create?name=unique", body: JSON.object(["Image": "alpine:3.22"]).data())
    async let first = gateway.handle(request)
    async let second = gateway.handle(request)
    let statuses = await [first.status, second.status].sorted()
    #expect(statuses == [201, 409])
    #expect(await runtime.createCount == 1)
    #expect(store.snapshot().containers.count == 1)
}

@Test func subprocessTimeoutStopsTheChild() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let pidFile = directory + "/child.pid"
    // exec preserves the PID and prevents a second process from holding the output pipes open.
    let command = #"printf '%s' "$$" > "$1" && exec /bin/sleep 60"#
    let deadline = ContinuousClock.now + .seconds(20)
    try await #require(throws: DeadlineExceeded.self) {
        _ = try await ProcessRunner(binary: "/bin/sh").run(["-c", command, "sh", pidFile], timeout: .seconds(2))
    }
    let pid = try #require(Int32(try String(contentsOfFile: pidFile, encoding: .utf8)))
    // Foundation can deliver pipe EOF before its process monitor finishes reaping the child.
    while kill(pid, 0) == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    let gone = kill(pid, 0) == -1 && errno == ESRCH
    #expect(gone, "Timed-out child PID \(pid) still exists")
    #expect(ContinuousClock.now < deadline, "Timeout must return well before the 60-second sleep finishes")
}

private struct OutputArrived: Error {}

@Test func subprocessOutputArrivesBeforeProcessExit() async throws {
    // Well below the child's 30 seconds, but not so tight that a loaded parallel run misses it.
    await #expect(throws: OutputArrived.self) {
        _ = try await ProcessRunner(binary: "/bin/sh")
            .stream(["-c", "printf ready; exec /bin/sleep 30"], timeout: .seconds(10)) { _, data in
                if String(decoding: data, as: UTF8.self) == "ready" { throw OutputArrived() }
            }
    }
}

/// Apple's build command deletes its export directory after SIGTERM. It must be able to write until then.
@Test(arguments: [true, false])
func subprocessWithGraceCleansUpBeforeItEnds(outputFails: Bool) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let export = directory + "/export"
    // The trap writes more than a pipe holds, with a builtin: another process could outlive the shell.
    let command = #"""
        trap 'printf %200000s; rmdir "$1"; exit 1' TERM
        mkdir "$1"; echo ready
        while :; do sleep 0.05; done
        """#
    let (ready, arrived) = AsyncStream.makeStream(of: Void.self)
    let run = Task {
        try await ProcessRunner(binary: "/bin/sh", grace: .seconds(30)).stream(["-c", command, "sh", export]) { _, _ in
            arrived.finish()
            if outputFails { throw OutputArrived() }
        }
    }
    for await _ in ready {}
    if !outputFails { run.cancel() }
    await #expect(throws: (any Error).self) { try await run.value }
    #expect(!FileManager.default.fileExists(atPath: export))
}

@Test func subprocessThatOutlastsItsGraceIsKilled() async throws {
    let started = ContinuousClock.now
    await #expect(throws: OutputArrived.self) {
        _ = try await ProcessRunner(binary: "/bin/sh", grace: .milliseconds(200))
            .stream(["-c", "trap '' TERM; echo ready; exec /bin/sleep 60"]) { _, _ in throw OutputArrived() }
    }
    #expect(ContinuousClock.now - started < .seconds(30))
}

@Test func nextExitWaitCanBeRegisteredBeforeStart() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(store: try Store(directory: directory), runtime: FixtureRuntime())
    let created = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=wait-test",
            body: JSON.object(["Image": "alpine:3.22"]).data()))
    #expect(created.status == 201)
    let waiting = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/wait-test/wait?condition=next-exit"))
    #expect(waiting.status == 200)
    #expect(waiting.stream != nil, "next-exit must wait for a future run, not return created status")
    let current = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/wait-test/wait?condition=not-running"))
    #expect(current.stream == nil)
    #expect(try JSON.decode(current.body)["StatusCode"].int == 0)
}

@Test func shortSubprocessesCannotLoseTermination() async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
        for _ in 0..<4 {
            group.addTask {
                for _ in 0..<25 {
                    let result = try await ProcessRunner(binary: "/usr/bin/true").run([])
                    #expect(result.code == 0)
                }
            }
        }
        try await group.waitForAll()
    }
}

@Test func imageRepositoryStripsTagNotRegistryPort() {
    #expect(imageRepository("alpine:3.22") == "alpine")
    #expect(imageRepository("localhost:5000/foo") == "localhost:5000/foo")
    #expect(imageRepository("localhost:5000/foo:bar") == "localhost:5000/foo")
    #expect(imageRepository("alpine@sha256:abcd") == "alpine")
}

@Test func linuxAmd64UsesRosetta() {
    #expect(linuxVMArch("linux/amd64") == ("amd64", true))
    #expect(linuxVMArch("") == ("arm64", false))
    #expect(linuxVMArch("linux/arm64") == ("arm64", false))
}

@Test func infoReportsImageCountAndDeadContainers() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    let info = try JSON.decode(
        (await gateway.handle(try Request(method: "GET", uri: "/info"))).body)
    #expect(info["Images"].int == 1)
    await runtime.addImage(danglingFixtureImage)
    let counted = try JSON.decode(
        (await gateway.handle(try Request(method: "GET", uri: "/info"))).body)
    #expect(counted["Images"].int == 2)

    let created = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=ghost",
            body: JSON.object(["Image": "alpine:3.22"]).data()))
    #expect(created.status == 201)
    try await runtime.delete("ghost", force: true)
    let listed = try JSON.decode(
        (await gateway.handle(try Request(method: "GET", uri: "/containers/json?all=true"))).body)
    #expect(listed.array.contains { $0["Names"].strings.contains("/ghost") && $0["State"].string == "dead" })
    let inspect = try JSON.decode(
        (await gateway.handle(try Request(method: "GET", uri: "/containers/ghost/json"))).body)
    #expect(inspect["State"]["Status"].string == "dead")
    #expect(inspect["State"]["Dead"].bool)
    #expect(inspect["HostConfig"]["NetworkMode"].string == "bridge")
    #expect(inspect["Config"]["ExposedPorts"].object.keys.contains("80/tcp"))
}

@Test func systemInfoReportsTheDaemonClockForComposeEventSubscriptions() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(store: try Store(directory: directory), runtime: FixtureRuntime())
    var previous: Date?
    for path in ["/info", "/v1.45/info"] {
        let before = Date()
        let response = await gateway.handle(try Request(method: "GET", uri: path))
        let after = Date()
        try #require(response.status == 200)
        let info = try JSON.decode(response.body)
        let time = try #require(parsedDate(info["SystemTime"].string))
        #expect(time >= before.addingTimeInterval(-0.001) && time <= after.addingTimeInterval(0.001))
        if let previous { #expect(time > previous) }
        previous = time
        if path == "/info" { try await Task.sleep(for: .milliseconds(10)) }
    }
}

@Test func danglingImageFilterMatchesUntaggedDigests() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.addImage(danglingFixtureImage)
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    func list(_ dangling: String) async throws -> [JSON] {
        let filters = try JSON.object(["dangling": .strings([dangling])]).data()
        let encoded =
            String(decoding: filters, as: UTF8.self)
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let response = await gateway.handle(try Request(method: "GET", uri: "/images/json?filters=" + encoded))
        return try JSON.decode(response.body).array
    }
    let dangling = try await list("true")
    let tagged = try await list("false")
    #expect(dangling.count == 1)
    #expect(dangling[0]["Id"].string == "sha256:danglingfixture")
    #expect(tagged.count == 1)
    #expect(tagged[0]["Id"].string == "sha256:fixture")
}

@Test func pushReplacesTagInsteadOfAppending() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    do {
        let response = try await requestDaemon(
            socket: server.socket, method: "POST", path: "/v1.45/images/alpine:3.22/push?tag=3.22")
        #expect(response.status == 200)
        #expect(await runtime.pushed == ["alpine:3.22"])
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test func killStoppedContainerConflictsAndNameFilterValidates() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(store: try Store(directory: directory), runtime: FixtureRuntime())
    let created = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=stopped-kill",
            body: JSON.object(["Image": "alpine:3.22"]).data()))
    #expect(created.status == 201)
    let killed = await gateway.handle(try Request(method: "POST", uri: "/containers/stopped-kill/kill"))
    #expect(killed.status == 409)
    let filters = "{\"name\":[\"(\"]}".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
    let listed = await gateway.handle(try Request(method: "GET", uri: "/containers/json?filters=" + filters))
    #expect(listed.status == 400)
    let byCase = await gateway.handle(try Request(method: "GET", uri: "/containers/STOPPED-KILL/json"))
    #expect(byCase.status == 200)
}

@Test func refusesToDeleteNetworkInUse() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(store: try Store(directory: directory), runtime: FixtureRuntime())
    let createdNet = await gateway.handle(
        try Request(
            method: "POST", uri: "/networks/create", body: JSON.object(["Name": "appnet"]).data()))
    #expect(createdNet.status == 201)
    let created = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=netted",
            body: JSON.object(["Image": "alpine:3.22", "HostConfig": ["NetworkMode": "appnet"]]).data()))
    #expect(created.status == 201)
    let busy = await gateway.handle(try Request(method: "DELETE", uri: "/networks/appnet"))
    #expect(busy.status == 409)
    #expect(await gateway.handle(try Request(method: "DELETE", uri: "/containers/netted?force=true")).status == 204)
    #expect(await gateway.handle(try Request(method: "DELETE", uri: "/networks/appnet")).status == 204)
}

func tarEntry(name: String, content: String, type: UInt8 = 48, end: Bool = true) -> Data {
    var header = Data(repeating: 0, count: 512)
    func put(_ text: String, _ offset: Int) {
        header.replaceSubrange(offset..<offset + text.utf8.count, with: text.utf8)
    }
    put(name, 0)
    put("0000644", 100)
    put(String(format: "%011o", content.utf8.count), 124)
    header[156] = type
    put("ustar", 257)
    for i in 148..<156 { header[i] = 32 }
    let checksum = header.reduce(0) { $0 + Int($1) }
    put(String(format: "%06o", checksum) + "\0 ", 148)
    var result = header + Data(content.utf8)
    result.append(Data(repeating: 0, count: (512 - content.utf8.count % 512) % 512))
    if end { result.append(Data(repeating: 0, count: 1024)) }
    return result
}

@Test func queryDecodesFormEncodedSpacesLikeGo() throws {
    let request = try Request(
        method: "POST", uri: "/commit?comment=two+words&changes=CMD+%5B%22a+b%22%5D&changes=ENV+A%2BB%3D1&empty=")
    #expect(request.value("comment") == "two words")
    #expect(request.query["changes"] == [#"CMD ["a b"]"#, "ENV A+B=1"])
    #expect(request.value("empty") == "")
}

@Test func imageReferencesSplitTagsFromDigestsLikeDocker() {
    let digest = "sha256:" + String(repeating: "a", count: 64)
    // Moby reports FamiliarString names, so inspect agrees with `docker image ls`.
    #expect(imageRepoReferences("docker.io/library/alpine:3.22") == (["alpine:3.22"], []))
    #expect(imageRepoReferences("docker.io/prom/prometheus:latest") == (["prom/prometheus:latest"], []))
    #expect(imageRepoReferences("docker.io/library/redis@" + digest) == ([], [.string("redis@" + digest)]))
    #expect(
        imageRepoReferences("docker.io/library/redis:8@" + digest) == (["redis:8"], [.string("redis@" + digest)]))
    #expect(imageRepoReferences("ghcr.io/library/app:1") == (["ghcr.io/library/app:1"], []))
    #expect(
        imageRepoReferences("localhost:5000/app:1@" + digest)
            == (["localhost:5000/app:1"], [.string("localhost:5000/app@" + digest)]))
    #expect(imageRepoReferences(digest) == ([], []))
    #expect(imageRepoReferences("") == ([], []))
}
