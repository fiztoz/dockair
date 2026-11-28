import Foundation
import Testing

@testable import DockAirCore

@Test func composeTimedPullUsesPinnedSchemaUnitsAndLocalTagTime() throws {
    let image: JSON = ["Metadata": ["LastTagTime": "1970-01-01T00:00:00.250Z"]]
    for (value, seconds): (String, TimeInterval) in [
        ("refresh", 0), ("daily", 86_400), ("weekly", 604_800),
        ("every_0s", 0), ("every_1w2d3h4m5s", 788_645), ("every_01m1m", 120),
    ] {
        let policy = try ComposePullPolicy(value)
        #expect(policy.requiresRefresh(.null))
        #expect(policy.requiresRefresh(["Created": "2999-01-01T00:00:00Z"]))
        #expect(!policy.requiresRefresh(image, now: Date(timeIntervalSince1970: seconds + 0.25)))
        #expect(policy.requiresRefresh(image, now: Date(timeIntervalSince1970: seconds + 0.26)))
    }
    for value in ["every_", "every_1.5h", "every_-1d", "every_1ms", "every_2", "every_99999999999d"] {
        #expect(throws: APIError.self) { try ComposePullPolicy(value) }
    }
    for value in ["", "missing", "if_not_present", "build", "never"] {
        #expect(try !ComposePullPolicy(value).requiresRefresh(.null))
    }
}

@Test func composeTimedPullRefreshesExpiredOrUnobservedTagsAndLeavesFreshTagsAlone() async throws {
    try await withComposeRecreationFixture { directory, store, runtime, _, socket in
        let client = ProcessRunner(binary: "docker", environment: ["DOCKER_CONFIG": directory])
        let name = try canonicalImageReference("alpine:3.22")
        func up(_ policy: String) async throws {
            let model: JSON = [
                "name": "refresh",
                "services": [
                    "app": ["image": "alpine:3.22", "network_mode": "none", "pull_policy": .string(policy)]
                ],
            ]
            let engine = ComposeOrchestrator(project: try ComposeProject(config: model.data()), socket: socket)
            _ = try await engine.prepareImages(existing: [:], mode: .automatic) { args, _ in
                _ = try await client.checked(["--host", "unix://" + socket] + args)
            }
        }
        // An image seeded outside this gateway has no recorded transfer time.
        try await up("daily")
        #expect(await runtime.pullPlatforms.count == 1)
        let initial = try #require(store.snapshot().imageTagTimes[name])
        try await up("every_1d2h")
        #expect(await runtime.pullPlatforms.count == 1)
        let old = Date(timeIntervalSinceNow: -2 * 86_400)
        try store.update { $0.imageTagTimes[name] = ImageTagTime(digest: initial.digest, date: old) }
        try await up("weekly")
        #expect(await runtime.pullPlatforms.count == 1)
        await runtime.rejectTimedPull("alpine:3.22")
        await #expect(throws: CommandError.self) { try await up("daily") }
        #expect(store.snapshot().imageTagTimes[name]?.date == old)
        await runtime.rejectTimedPull(nil)
        try await up("every_1d")
        #expect(await runtime.pullPlatforms.count == 2)
        #expect(try #require(store.snapshot().imageTagTimes[name]).date > old)
    }
}

@Test func imageTagTimesSurviveGatewayRestartAndCannotFollowAReplacedReference() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = FixtureRuntime()
    let name = try canonicalImageReference("alpine:3.22")
    let digest = try imageIdentity(fixtureImage)
    let old = Date(timeIntervalSince1970: 1_700_000_000)
    let newer = old.addingTimeInterval(3600)
    let first: JSON = ["digest": .string(digest)]
    let alias = "example/other:one"
    var aliases = [fixtureImage, fixtureImage]
    aliases[1]["configuration"]["name"] = .string(alias)
    do {
        let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
        try await gateway.recordImageUpdates([LoadedImage(reference: "alpine:3.22", descriptor: first)], now: old)
        try await gateway.recordImageUpdates([LoadedImage(reference: alias, descriptor: first)], now: newer)
    }
    let store = try Store(directory: directory)
    let gateway = Gateway(store: store, runtime: runtime)
    #expect(store.snapshot().imageTagTimes[name]?.date == old)
    #expect(
        await gateway.lastImageTagTime(aliases, digest: digest)
            == newer.ISO8601Format(.init(includingFractionalSeconds: true)))
    #expect(await gateway.lastImageTagTime(aliases, digest: "sha256:moved") == nil)
    try await gateway.forgetImageUpdate(reference: alias, digest: "sha256:outdated")
    #expect(store.snapshot().imageTagTimes.count == 2)
    try await gateway.forgetImageUpdate(reference: alias, digest: digest)
    #expect(
        await gateway.lastImageTagTime(aliases, digest: digest)
            == old.ISO8601Format(.init(includingFractionalSeconds: true)))
}

extension FixtureRuntime {
    fileprivate func rejectTimedPull(_ reference: String?) { failingTransferReference = reference }
}
