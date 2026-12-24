import Foundation
import Testing

@testable import DockAirCore

/// A fake `container` that records its arguments, prints progress and
/// optionally fails, standing in for Apple's build plugin.
private func fakeContainer(_ directory: String, code: Int32) throws -> String {
    let path = directory + "/container"
    try """
    #!/bin/sh
    printf '%s\\n' "$@" > "\(directory)/arguments"
    echo "#1 building with apple"
    echo "#2 DONE"
    exit \(code)

    """.write(toFile: path, atomically: true, encoding: .utf8)
    chmod(path, 0o700)
    return path
}

/// A client can also leave before the response starts.
@Test(arguments: [true, false])
func classicBuildDeletesItsContext(starts: Bool) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(
        store: try Store(directory: directory + "/state"), runtime: FixtureRuntime(),
        containerBinary: try fakeContainer(directory, code: 0))
    let context = rootfsTar([rootfsTarEntry("Dockerfile", content: Data("FROM scratch\n".utf8))])
    if starts {
        try context.write(to: URL(fileURLWithPath: directory + "/context.tar"))
        let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
        let result = try? await ProcessRunner(binary: "/usr/bin/curl").checked(
            [
                "--silent", "--unix-socket", server.socket, "--data-binary", "@" + directory + "/context.tar",
                "http://localhost/build",
            ], timeout: .seconds(10))
        await server.stop()
        #expect(result.map { String(decoding: $0, as: UTF8.self).contains("building with apple") } == true)
    } else {
        #expect(await gateway.handle(try Request(method: "POST", uri: "/build", body: context)).stream != nil)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory + "/state/builds") == [])
}

@Test func classicBuildDefersDefaultBridgeStartupWhilePeerNetworkIsActive() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    await runtime.replaceSnapshot("peer", with: ["status": ["state": "running", "networks": [["network": "app"]]]])
    let gateway = Gateway(
        store: try Store(directory: directory + "/state"), runtime: runtime,
        containerBinary: try fakeContainer(directory, code: 0), anchorDefaultNetwork: true)
    let archive = directory + "/context.tar"
    try rootfsTar([rootfsTarEntry("Dockerfile", content: Data("FROM scratch\n".utf8))]).write(
        to: URL(fileURLWithPath: archive))
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    do {
        let result = try await ProcessRunner(binary: "/usr/bin/curl").checked(
            ["--silent", "--unix-socket", server.socket, "--data-binary", "@" + archive, "http://localhost/build"],
            timeout: .seconds(10))
        #expect(String(decoding: result, as: UTF8.self).contains("deferred"))
        #expect(!FileManager.default.fileExists(atPath: directory + "/arguments"))
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}

@Test(arguments: [Int32(0), 3])
func quietClassicBuildsNeverPassQuietToApple(code: Int32) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let gateway = Gateway(
        store: try Store(directory: directory + "/state"), runtime: runtime,
        containerBinary: try fakeContainer(directory, code: code))
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    do {
        let context = directory + "/context"
        try FileManager.default.createDirectory(atPath: context, withIntermediateDirectories: true)
        try "FROM alpine:3.22\n".write(toFile: context + "/Dockerfile", atomically: true, encoding: .utf8)
        _ = try await ProcessRunner(binary: "/usr/bin/tar").checked(
            ["-cf", directory + "/context.tar", "-C", context, "."], timeout: .seconds(10))
        let result = try await ProcessRunner(binary: "/usr/bin/curl").run(
            [
                "--silent", "--show-error", "--unix-socket", server.socket, "--data-binary",
                "@" + directory + "/context.tar", "-H", "Content-Type: application/x-tar",
                "http://localhost/v1.45/build?t=quiet:1&q=1",
            ], timeout: .seconds(10))
        let body = String(decoding: result.stdout, as: UTF8.self)
        let arguments = try String(contentsOfFile: directory + "/arguments", encoding: .utf8)
            .split(separator: "\n").map(String.init)
        #expect(!arguments.contains("--quiet"))
        #expect(!arguments.contains("-q"))
        #expect(arguments.contains("quiet:1"))
        // Progress is withheld; a failure still reports the build log tail. Success ends,
        // as in Moby, with the image ID as the only stream line.
        if code == 0 {
            #expect(!body.contains("building with apple"))
            #expect(body.contains("\"aux\""))
            let streams = body.split(separator: "\n").map { try? JSON.decode(Data($0.utf8)) }
                .compactMap { $0?["stream"] }.filter { $0 != .null }.map(\.string)
            #expect(streams.count == 1 && streams[0].hasPrefix("sha256:") && streams[0].hasSuffix("\n"), "\(streams)")
        } else {
            #expect(!body.contains("\"stream\""))
            #expect(body.contains("exited 3"))
            #expect(body.contains("building with apple"))
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
