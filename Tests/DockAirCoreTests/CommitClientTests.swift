import Foundation
import Testing

@testable import DockAirCore

extension FixtureRuntime {
    fileprivate func setImageLoadReferences(_ references: [String]) { imageLoadReferences = references }
}

@Test(.enabled(if: (try? executablePath("node")) != nil && (try? executablePath("docker")) != nil))
func commitDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let name = "commit-client-source"
    let created = await gateway.handle(
        try Request(
            method: "POST", uri: "/containers/create?name=" + name,
            body: JSON.object(["Image": "alpine:3.22", "Env": ["MODE=dev"], "Labels": ["team": "blue"]]).data()))
    try #require(created.status == 201, "\(String(decoding: created.body, as: UTF8.self))")
    let record = try store.container(name)
    var native = try await runtime.container(record.runtimeName)
    native["status"]["state"] = "running"
    await runtime.replaceSnapshot(record.runtimeName, with: native)

    let rootfs = directory + "/rootfs"
    try FileManager.default.createDirectory(atPath: rootfs + "/etc", withIntermediateDirectories: true)
    try Data("3.22.0\n".utf8).write(to: URL(fileURLWithPath: rootfs + "/etc/alpine-release"))
    let rootfsTar = directory + "/rootfs.tar"
    let tar = try await ProcessRunner(binary: "/usr/bin/tar", environment: [:]).run(
        ["-cf", rootfsTar, "-C", rootfs, "etc"], timeout: .seconds(10))
    try #require(tar.code == 0, "\(String(decoding: tar.stderr, as: UTF8.self))")
    let layerData = try Data(contentsOf: URL(fileURLWithPath: rootfsTar))
    await runtime.setExportContent(layerData)
    await runtime.setImageLoadReferences(["docker.io/library/committed:v1"])

    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().path
    do {
        let result = try await ProcessRunner(binary: executablePath("node"), environment: environment).run(
            [
                root + "/scripts/tests/fixtures/commit-client.mjs", server.socket, name,
                try executablePath("docker"),
            ], timeout: .seconds(60))
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        #expect(String(decoding: result.stdout, as: UTF8.self).contains("commit-client-ok"))
        // Two commits and one explicit export succeed; rejected requests do not export.
        #expect(await runtime.exports == Array(repeating: record.runtimeName, count: 3))
        let archives = await runtime.loadedImageArchives
        #expect(archives.count == 2)

        // The first archive is the tagged commit carrying the CLI's --change, -m and -a options.
        let unpacked = directory + "/layout"
        try FileManager.default.createDirectory(atPath: unpacked, withIntermediateDirectories: true)
        try archives[0].write(to: URL(fileURLWithPath: unpacked + ".tar"))
        _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(
            ["-xf", unpacked + ".tar", "-C", unpacked], timeout: .seconds(10))
        func blob(_ digest: String) throws -> JSON {
            try JSON.decode(
                Data(contentsOf: URL(fileURLWithPath: unpacked + "/blobs/sha256/" + digest.dropFirst(7))))
        }
        let index = try JSON.decode(Data(contentsOf: URL(fileURLWithPath: unpacked + "/index.json")))
        let manifest = try blob(index["manifests"].array[0]["digest"].string)
        let config = try blob(manifest["config"]["digest"].string)
        // The CLI sends the normalized repository and the tag separately.
        let annotations = index["manifests"].array[0]["annotations"]
        #expect(annotations["org.opencontainers.image.ref.name"] == "docker.io/library/committed:v1")
        #expect(annotations["com.apple.containerization.image.name"] == "docker.io/library/committed:v1")
        let layer = try Data(
            contentsOf: URL(
                fileURLWithPath: unpacked + "/blobs/sha256/"
                    + manifest["layers"].array[0]["digest"].string.dropFirst(7)))
        #expect(layer == layerData)
        #expect(config["config"]["Cmd"] == ["serve"])
        #expect(
            config["config"]["OnBuild"] == [
                #"RUN ["echo", "hello world"]"#, "COPY --from=builder /src /dst",
            ])
        #expect(config["config"]["Env"] == ["MODE=prod", "PATH=/bin:/usr/bin"])
        #expect(config["config"]["ExposedPorts"] == ["80/tcp": [:], "8080/tcp": [:]])
        #expect(config["config"]["Labels"] == ["team": "blue"])
        #expect(config["author"] == "Dev")
        #expect(config["history"].array[0]["comment"] == "snapshot")
        await gateway.closeStreams()
        await server.stop()
    } catch {
        await gateway.closeStreams()
        await server.stop()
        throw error
    }
}
