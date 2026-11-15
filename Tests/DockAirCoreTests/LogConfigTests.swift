import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func logConfigDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: FixtureRuntime())
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    func create(_ arguments: [String]) async throws -> (code: Int32, id: String, stderr: String) {
        let result = try await docker.run(["create"] + arguments + ["alpine:3.22", "true"])
        return (
            result.code, String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
            String(decoding: result.stderr, as: UTF8.self)
        )
    }
    func logConfig(_ id: String) async throws -> String {
        let result = try await docker.run(["inspect", "--format", "{{json .HostConfig.LogConfig}}", id])
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    do {
        let plain = try await create([])
        #expect(plain.code == 0 && !plain.stderr.contains("WARNING"), "\(plain.stderr)")
        #expect(try await logConfig(plain.id) == #"{"Type":"json-file","Config":{}}"#)

        let named = try await create(["--log-driver", "json-file"])
        #expect(named.code == 0 && !named.stderr.contains("WARNING"), "\(named.stderr)")
        #expect(try await logConfig(named.id) == #"{"Type":"json-file","Config":{}}"#)

        // Compose `logging: {driver: json-file, options: {max-size: 10m, max-file: "3"}}`.
        let rotated = try await create([
            "--log-driver", "json-file", "--log-opt", "max-size=10m", "--log-opt", "max-file=3",
        ])
        #expect(rotated.code == 0, "\(rotated.stderr)")
        #expect(
            rotated.stderr.contains(
                "WARNING: DockAir keeps container output in one unrotated log; log options max-file, max-size are not applied."
            ), "\(rotated.stderr)")
        #expect(try await logConfig(rotated.id).contains(#""max-size":"10m""#))

        for (arguments, text) in [
            (["--log-driver", "local"], "logging driver local"),
            (["--log-driver", "none"], "logging driver none"),
            (["--log-opt", "mode=non-blocking"], "unknown log opt 'mode' for json-file log driver"),
        ] {
            let result = try await create(arguments)
            #expect(result.code != 0, "\(arguments)")
            #expect(result.stderr.contains(text), "\(arguments): \(result.stderr)")
        }
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
