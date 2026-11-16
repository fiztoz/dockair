import Foundation
import Testing

@testable import DockAirCore

private func digest(_ character: Character) -> String { "sha256:" + String(repeating: character, count: 64) }

private func storeImage(_ name: String, digest: String) -> JSON {
    [
        "configuration": [
            "name": .string(name), "creationDate": "2026-09-08T00:00:00Z", "descriptor": ["digest": .string(digest)],
        ],
        "variants": [
            [
                "platform": ["os": "linux", "architecture": "arm64"], "size": 10,
                "config": ["config": [:], "rootfs": ["type": "layers", "diff_ids": []]],
            ]
        ],
    ]
}

private func nativeUser(_ name: String, digest: String, state: String) -> JSON {
    [
        "id": .string(name), "status": ["state": .string(state), "networks": []],
        "configuration": ["labels": [:], "image": ["reference": "", "descriptor": ["digest": .string(digest)]]],
    ]
}

/// Moby's references: two tags in one repository (a), a tag and a digest reference in one
/// repository (b), images used by a stopped (c) and a running (d) container, and an untagged
/// import (e), which DockAir stores under its digest.
private func imageDeleteFixture(_ directory: String) async throws -> (Gateway, FixtureRuntime) {
    let runtime = FixtureRuntime()
    for image in [
        storeImage("docker.io/library/app:1", digest: digest("a")),
        storeImage("docker.io/library/app:2", digest: digest("a")),
        storeImage("docker.io/library/solo:1", digest: digest("b")),
        storeImage("docker.io/library/solo@" + digest("b"), digest: digest("b")),
        storeImage("docker.io/library/used:1", digest: digest("c")),
        storeImage("docker.io/library/live:1", digest: digest("d")),
        storeImage(digest("e"), digest: digest("e")),
    ] { await runtime.addImage(image) }
    await runtime.replaceSnapshot(
        "stopped-user", with: nativeUser("stopped-user", digest: digest("c"), state: "stopped"))
    await runtime.replaceSnapshot(
        "running-user", with: nativeUser("running-user", digest: digest("d"), state: "running"))
    return (Gateway(store: try Store(directory: directory), runtime: runtime), runtime)
}

@Test func imageDeleteFollowsMobyReferenceAndIDRules() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, runtime) = try await imageDeleteFixture(directory)
    func delete(_ name: String, force: Bool = false) async throws -> (Int, JSON) {
        let response = await gateway.handle(
            try Request(method: "DELETE", uri: "/v1.45/images/\(name)" + (force ? "?force=1" : "")))
        return (response.status, try JSON.decode(response.body))
    }
    func records(_ json: JSON) -> [String] {
        json.array.map {
            $0["Untagged"] != .null ? "Untagged " + $0["Untagged"].string : "Deleted " + $0["Deleted"].string
        }
    }

    // An ID whose references are two tags needs force, then removes all of them.
    let (multiple, refused) = try await delete(String(digest("a").dropFirst(7).prefix(12)))
    #expect(multiple == 409)
    #expect(refused["message"].string.contains("(must be forced) - image is referenced in multiple repositories"))
    // A name removes only itself while other references remain.
    #expect(records(try await delete("app:1").1) == ["Untagged app:1"])
    #expect(records(try await delete(digest("a"), force: true).1) == ["Untagged app:2", "Deleted \(digest("a"))"])

    // A repository's last tag takes its digest references with it.
    #expect(
        records(try await delete("solo:1").1) == [
            "Untagged solo:1", "Untagged solo@\(digest("b"))", "Deleted \(digest("b"))",
        ])

    // A container's image: a name needs force; a stopped user then lets the image go.
    let (used, usedError) = try await delete("used:1")
    #expect(used == 409 && usedError["message"].string.contains("container stopped-user is using its referenced image"))
    #expect(records(try await delete("used:1", force: true).1) == ["Untagged used:1", "Deleted \(digest("c"))"])

    // A running user cannot be forced by ID; by name the image is kept and not reported deleted.
    let (live, liveError) = try await delete(digest("d"), force: true)
    #expect(live == 409 && liveError["message"].string.contains("(cannot be forced) - image is being used by running"))
    #expect(records(try await delete("live:1", force: true).1) == ["Untagged live:1"])

    // An untagged import has no name to report.
    #expect(records(try await delete(digest("e")).1) == ["Deleted \(digest("e"))"])
    let left = await runtime.listedImages.map { $0["configuration"]["descriptor"]["digest"].string }
    #expect(Set(left).isDisjoint(with: ["a", "b", "c", "d", "e"].map { digest(Character($0)) }))
    #expect(try await delete("missing:1").0 == 404)
}

@Test func singleReferenceMatchesMoby() {
    #expect(isSingleReference(["docker.io/library/a:1"]))
    #expect(isSingleReference(["docker.io/library/a:1", "docker.io/library/a@" + digest("1")]))
    #expect(isSingleReference(["docker.io/library/a@" + digest("1"), "docker.io/library/a@" + digest("2")]))
    #expect(!isSingleReference([]))
    #expect(!isSingleReference(["docker.io/library/a:1", "docker.io/library/a:2"]))
    #expect(!isSingleReference(["docker.io/library/a:1", "docker.io/library/b@" + digest("1")]))
}

@Test(.enabled(if: (try? executablePath("docker")) != nil))
func imageDeleteDockerClient() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let (gateway, _) = try await imageDeleteFixture(directory + "/state")
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DOCKER_") }
    environment["DOCKER_CONFIG"] = directory + "/docker-config"
    environment["DOCKER_HOST"] = "unix://" + server.socket
    try privateDirectory(environment["DOCKER_CONFIG"]!)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: environment)
    do {
        let id = String(digest("a").dropFirst(7).prefix(12))
        let refused = try await docker.run(["rmi", id])
        #expect(refused.code != 0)
        #expect(
            String(decoding: refused.stderr, as: UTF8.self).contains("image is referenced in multiple repositories"))
        let forced = try await docker.run(["rmi", "-f", id])
        #expect(forced.code == 0, "\(String(decoding: forced.stderr, as: UTF8.self))")
        #expect(
            String(decoding: forced.stdout, as: UTF8.self)
                == "Untagged: app:1\nUntagged: app:2\nDeleted: \(digest("a"))\n")
        await server.stop()
    } catch {
        await server.stop()
        throw error
    }
}
