import Darwin
import Foundation
import Testing

@testable import DockAirCore

/// Opt-in: creates real microVMs in the active Apple Container service.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeDockerCLI() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let store = try Store(directory: directory + "/state")
    let binary = ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"]!
    let gateway = Gateway(store: store, runtime: runtime, containerBinary: binary)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_HOST"] = "unix://" + server.socket
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_BUILDKIT"] = "0"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    let suffix = String(newID().prefix(10))
    let name = "dockair-swift-" + suffix
    let volume = "dockair-volume-" + suffix
    let network = "dockair-net-" + suffix
    let tag = "dockair-swift-build:" + suffix
    let alpine = "alpine@sha256:bfe7ceb9f09ec0566c48fb93356e45a47a00be5a1dd14fa5b909e7709c66b034"
    @Sendable func call(_ args: [String], code: Int32 = 0) async throws -> CommandResult {
        try FileHandle.standardError.write(contentsOf: Data("Checking docker \(args.joined(separator: " "))\n".utf8))
        let result = try await docker.run(args, timeout: .seconds(300))
        #expect(
            !String(decoding: result.stderr, as: UTF8.self).contains("error waiting for container"),
            "Docker registered a wait request that the gateway could not handle")
        guard result.code == code else {
            throw APIError(
                500,
                "docker \(args.joined(separator: " ")) exited \(result.code), expected \(code):\n\(String(decoding: result.stdout + result.stderr, as: UTF8.self))"
            )
        }
        return result
    }
    @Sendable func text(_ args: [String], code: Int32 = 0) async throws -> String {
        let result = try await call(args, code: code)
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    @Sendable func cleanup() async {
        await server.stop()
        for record in store.snapshot().containers.values { try? await runtime.delete(record.runtimeName, force: true) }
        for record in store.snapshot().networks.values {
            try? await gateway.removeServiceDNS(record)
            try? await runtime.deleteNetwork(record["Name"].string)
        }
        try? await runtime.deleteImage(tag + "-copy")
        try? await runtime.deleteImage(tag)
    }
    do {
        #expect(try await text(["version", "--format", "{{.Server.APIVersion}}"]) == dockerAPIVersion)
        #expect(try await text(["info", "--format", "{{.Driver}}"]) == "apple-container")
        // A tag pull would move alpine:3.22 under concurrent native tests
        // whenever upstream republishes it; a digest pull exercises the same path.
        // Inspect, run and build from that same reference: pulling a digest does
        // not guarantee that the tag exists in a cold or independently used store.
        _ = try await call(["pull", alpine])
        _ = try await call(["image", "ls"])
        #expect(try await text(["image", "inspect", alpine, "--format", "{{.Architecture}}"]) == "arm64")
        _ = try await call(["volume", "create", "--label", "purpose=dockair-test", volume])
        #expect(
            try await text(["volume", "ls", "--filter", "label=purpose=dockair-test", "--format", "{{.Name}}"])
                .contains(volume))
        _ = try await call([
            "run", "-d", "--name", name, "--memory", "256m", "--cpus", "1", "--network", "none",
            "--mount", "type=volume,source=\(volume),target=/data", alpine, "sh", "-c",
            "echo dockair-ready; sleep 300",
        ])
        #expect(try await text(["inspect", name, "--format", "{{.State.Running}}"]) == "true")
        #expect(try await text(["ps", "--filter", "name=" + name, "--format", "{{.Names}}"]) == name)
        #expect(try await text(["logs", name]).contains("dockair-ready"))
        let execution = try await call(
            ["exec", name, "sh", "-c", "printf 'exec-ok\\n'; printf 'exec-err\\n' >&2; exit 7"], code: 7)
        #expect(String(decoding: execution.stdout, as: UTF8.self) == "exec-ok\n")
        #expect(String(decoding: execution.stderr, as: UTF8.self) == "exec-err\n")
        _ = try await call(["exec", name, "sh", "-c", "printf shared-data > /data/proof.txt"])
        let reader = name + "-reader"
        _ = try await call([
            "run", "-d", "--name", reader, "--memory", "256m", "--cpus", "1", "--network", "none",
            "--mount", "type=volume,source=\(volume),target=/data,readonly", alpine, "sleep", "300",
        ])
        #expect(try await text(["exec", reader, "cat", "/data/proof.txt"]) == "shared-data")
        _ = try await call(["exec", reader, "sh", "-c", "echo forbidden > /data/proof.txt"], code: 1)
        _ = try await call(["rm", "--force", reader])
        _ = try await call(["volume", "rm", volume], code: 1)
        _ = try await call(["stop", "--time", "1", name])
        _ = try await call(["start", name])
        _ = try await call(["rm", "--force", name])
        _ = try await call(["volume", "rm", volume])
        _ = try await call(["network", "create", network])
        _ = try await call(["network", "inspect", network])
        _ = try await call(["network", "rm", network])

        let exitName = name + "-exit"
        _ = try await call([
            "run", "-d", "--name", exitName, "--memory", "256m", "--cpus", "1", "--network", "none",
            alpine, "sh", "-c", "sleep 1; exit 23",
        ])
        #expect(try await text(["wait", exitName]) == "23")
        #expect(try await text(["inspect", exitName, "--format", "{{.State.ExitCode}}"]) == "23")
        _ = try await call(["rm", exitName])

        let port = try availablePort()
        let httpName = name + "-http"
        _ = try await call([
            "run", "-d", "--name", httpName, "--memory", "256m", "--cpus", "1", "-p", "127.0.0.1:\(port):80",
            "python:3.12-alpine", "sh", "-c",
            "mkdir -p /www; printf dockair-http-ok > /www/index.html; python3 -m http.server 80 --directory /www",
        ])
        let curl = ProcessRunner(binary: "/usr/bin/curl")
        var ready = false
        for _ in 0..<40 {
            let result = try await curl.run(
                ["--noproxy", "*", "--silent", "--max-time", "1", "http://127.0.0.1:\(port)"], timeout: .seconds(2))
            if result.code == 0 && String(decoding: result.stdout, as: UTF8.self) == "dockair-http-ok" {
                ready = true
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(ready, "published port did not become ready")
        _ = try await call(["rm", "--force", httpName])

        if ProcessInfo.processInfo.environment["DOCKAIR_TEST_BUILD"] == "1" {
            let context = directory + "/build"
            try privateDirectory(context)
            try Data(
                "FROM \(alpine)\nRUN printf built > /proof.txt\nENTRYPOINT [\"cat\"]\nCMD [\"/proof.txt\"]\n".utf8
            ).write(
                to: URL(fileURLWithPath: context + "/Dockerfile"))
            let builderBefore = try await runtime.container("buildkit")
            _ = try await call(["build", "--tag", tag, context])
            let builderAfter = try await runtime.container("buildkit")
            #expect(builderAfter["configuration"]["creationDate"] == builderBefore["configuration"]["creationDate"])
            #expect(builderAfter["status"]["startedDate"] == builderBefore["status"]["startedDate"])
            _ = try await call(["image", "inspect", tag])
            let builtName = name + "-built"
            _ = try await call(["run", "-d", "--name", builtName, "--network", "none", tag])
            #expect(try await text(["wait", builtName]) == "0")
            #expect(try await text(["logs", builtName]) == "built")
            _ = try await call(["rm", builtName])
            _ = try await call([
                "run", "-d", "--name", builtName, "--network", "none",
                "--entrypoint", "", tag, "printf", "cleared",
            ])
            #expect(try await text(["wait", builtName]) == "0")
            #expect(try await text(["logs", builtName]) == "cleared")
            _ = try await call(["rm", builtName])
            _ = try await call(["tag", tag, tag + "-copy"])
            _ = try await call(["rmi", tag + "-copy"])
            _ = try await call(["rmi", tag])
        }
        await cleanup()
    } catch {
        let observations = await gateway.observedExits
        for record in store.snapshot().containers.values {
            let native = try? await runtime.container(record.runtimeName)
            let diagnostic: JSON = [
                "name": .string(record.name), "nativeStatus": native?["status"] ?? .null,
                "savedExit": record.exitCode.map { .integer(Int64($0)) } ?? .null,
                "observationFailure": record.runID.flatMap { observations.failure($0) }.map(JSON.string) ?? .null,
            ]
            if let data = try? diagnostic.data() { FileHandle.standardError.write(data + Data("\n".utf8)) }
        }
        await cleanup()
        throw error
    }
}

func availablePort() throws -> UInt16 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard result == 0 else { throw POSIXError(.EADDRINUSE) }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let named = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    guard named == 0 else { throw POSIXError(.EIO) }
    return UInt16(bigEndian: address.sin_port)
}
