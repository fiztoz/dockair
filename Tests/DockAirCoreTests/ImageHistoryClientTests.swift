import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func imageHistoryDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    var image = historyFixtureImage()
    var variant = image["variants"].array[0]
    var history = variant["config"]["history"].array
    history[2]["created_by"] = "RUN\tinstall"
    variant["config"]["history"] = .array(history)
    image["variants"] = [variant]
    await runtime.addImage(image)
    let gateway = Gateway(store: try Store(directory: directory + "/state"), runtime: runtime)
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    environment["DOCKER_HOST"] = "unix://" + server.socket
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        let result = try await docker.run([
            "image", "history", "--no-trunc", "--human=false", "--format", "{{json .}}", historyFixtureName,
        ])
        #expect(result.code == 0, "\(String(decoding: result.stderr, as: UTF8.self))")
        let rows = try String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map {
            try JSON.decode(Data($0.utf8))
        }
        #expect(rows.count == 4)
        #expect(rows.first?["ID"].string == historyFixtureID)
        #expect(rows.dropFirst().allSatisfy { $0["ID"] == "<missing>" })
        #expect(
            rows.map { $0["CreatedBy"].string } == ["CMD [\"serve\"]", "RUN install", "LABEL version=1", "ADD base /"])
        #expect(rows.map { $0["Size"].string } == ["0", "222", "0", "111"])
        #expect(rows.last?["Comment"] == "base")
        let quiet = try await docker.run(["history", "--quiet", "--no-trunc", "aaaaaaaaaaaa"])
        #expect(quiet.code == 0, "\(String(decoding: quiet.stderr, as: UTF8.self))")
        #expect(
            String(decoding: quiet.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
                == [historyFixtureID, "<missing>", "<missing>", "<missing>"])
        let absent = try await docker.run(["history", "cccccccccccc"])
        #expect(absent.code != 0)
        #expect(String(decoding: absent.stderr, as: UTF8.self).contains("No such image"))
        let platform = try await docker.run(["history", "--platform", "linux/arm64", historyFixtureName])
        #expect(platform.code != 0)
        #expect(String(decoding: platform.stderr, as: UTF8.self).contains("platform"))
        #expect(await runtime.executionCount == 0)
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
