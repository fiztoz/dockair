import Foundation
import Testing

@testable import DockAirCore

@Test func tmpfsMountOptionsFollowMobysConversion() throws {
    func options(_ mount: JSON) throws -> String { try tmpfsMountOptions(mount) }
    #expect(try options(["Type": "tmpfs", "Target": "/x"]) == "")
    #expect(
        try options([
            "Type": "tmpfs", "Target": "/x", "ReadOnly": true,
            "TmpfsOptions": ["SizeBytes": .integer(64 << 20), "Mode": .integer(0o1777)],
        ]) == "ro,mode=1777,size=64m")
    #expect(try options(["TmpfsOptions": ["SizeBytes": .integer(2 << 30)]]) == "size=2g")
    #expect(try options(["TmpfsOptions": ["SizeBytes": 3072]]) == "size=3k")
    #expect(try options(["TmpfsOptions": ["SizeBytes": 1536]]) == "size=1536")
    #expect(try options(["TmpfsOptions": ["Mode": .integer(0o700)]]) == "mode=700")
    for (mount, text) in [
        (["Source": "/tmp"] as JSON, "field Source must not be specified"),
        (["BindOptions": ["Propagation": "rprivate"]], "field BindOptions must not be specified"),
        (["VolumeOptions": ["NoCopy": true]], "field VolumeOptions must not be specified"),
        (["TmpfsOptions": ["SizeBytes": -1]], "tmpfs size cannot be negative"),
        (["TmpfsOptions": ["Mode": .integer(0o10000)]], "tmpfs mode"),
    ] {
        do {
            _ = try options(mount)
            Issue.record("expected: \(text)")
        } catch {
            #expect(String(describing: error).contains(text), "\(error)")
        }
    }
    #expect(throws: (any Error).self) { try options(["TmpfsOptions": ["Options": [["noexec"]]]]) }
    #expect(
        try tmpfsMounts([
            "HostConfig": [
                "Tmpfs": ["/run": "", "/cache": "size=1m"],
                "Mounts": [
                    ["Type": "bind", "Source": "/tmp", "Target": "/b"],
                    ["Type": "tmpfs", "Target": "/x", "TmpfsOptions": ["SizeBytes": .integer(8 << 20)]],
                ],
            ]
        ]) == ["/cache:size=1m", "/run", "/x:size=8m"])
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func tmpfsMountDockerClient() async throws {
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
    let source = directory + "/source"
    try privateDirectory(source)
    do {
        let created = try await docker.run([
            "create", "--mount", "type=tmpfs,target=/scratch,tmpfs-size=64m,tmpfs-mode=1770", "--tmpfs", "/run",
            "alpine:3.22", "true",
        ])
        #expect(created.code == 0, "\(String(decoding: created.stderr, as: UTF8.self))")
        let record = try #require(await runtime.lastRecord)
        #expect(try tmpfsMounts(record.config) == ["/run", "/scratch:mode=1770,size=64m"])
        #expect(record.mounts.isEmpty)
        #expect(stoppedArchiveBlockedPaths(record).contains("/scratch"))
        for (arguments, text) in [
            (["--tmpfs", "/data", "--mount", "type=tmpfs,target=/data"], "duplicate mount destination /data"),
            (["--tmpfs", "/data", "-v", source + ":/data"], "duplicate mount destination /data"),
            (
                ["--mount", "type=tmpfs,target=/x", "--mount", "type=tmpfs,target=/x/"],
                "duplicate mount destination /x"
            ),
        ] {
            let result = try await docker.run(["create"] + arguments + ["alpine:3.22", "true"])
            #expect(result.code != 0, "\(arguments)")
            #expect(String(decoding: result.stderr, as: UTF8.self).contains(text), "\(arguments)")
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
