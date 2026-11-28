import Foundation
import Testing

@testable import DockAirCore

private func explicitPull(
    _ definitions: JSON, services: [String] = [], includeDependencies: Bool = false, ignoreBuildable: Bool = false,
    policy: String? = nil, platform: String = "linux/arm64"
) throws -> ComposeImagePullPlan {
    let model: JSON = ["name": "pullcheck", "services": definitions]
    return try ComposeImagePullPlan(
        config: model.data(), services: services, includeDependencies: includeDependencies,
        ignoreBuildable: ignoreBuildable,
        policy: policy, defaultPlatform: platform)
}

@Test func composeExplicitPullSelectsOnlyRequestedServicesOrTheirDependencies() throws {
    let services: JSON = [
        "app": ["image": "app:1", "depends_on": ["db": ["condition": "service_started"]]],
        "db": ["image": "db:1", "depends_on": ["cache": ["condition": "service_healthy"]]],
        "cache": ["image": "cache:1"], "tool": ["image": "tool:1"], "local": ["build": ["context": "/tmp"]],
    ]
    #expect(Set(try explicitPull(services).images.map(\.reference)) == ["app:1", "db:1", "cache:1", "tool:1"])
    #expect(try explicitPull(services, services: ["app"]).images.map(\.reference) == ["app:1"])
    let transitive = try explicitPull(services, services: ["app"], includeDependencies: true)
    #expect(Set(transitive.images.map(\.reference)) == ["app:1", "db:1", "cache:1"])
    #expect(throws: APIError.self) { try explicitPull(services, services: ["absent"]) }
}

@Test func composeExplicitPullFollowsDependencyEdgesOnlyToServicesInTheModel() throws {
    // A full normalization keeps an edge into an inactive profile but omits that service.
    let started: JSON = ["condition": "service_started", "required": true]
    let optional: JSON = ["condition": "service_started", "required": false]
    let services: JSON = [
        "app": ["image": "app:1", "depends_on": ["db": started, "opt": optional, "gated": optional]],
        "db": ["image": "db:1", "depends_on": ["netns": started]],
        "worker": ["image": "worker:1", "depends_on": ["db": started]],
        "netns": ["image": "netns:1"], "opt": ["image": "opt:1"], "tool": ["image": "tool:1"],
    ]
    func pulled(_ names: [String]) throws -> Set<String> {
        Set(try explicitPull(services, services: names, includeDependencies: true).images.map(\.reference))
    }
    #expect(try pulled(["app"]) == ["app:1", "db:1", "netns:1", "opt:1"])
    #expect(try pulled(["db"]) == ["db:1", "netns:1"])
    #expect(try pulled(["app", "worker"]) == ["app:1", "db:1", "netns:1", "opt:1", "worker:1"])
    #expect(try pulled([]) == ["app:1", "db:1", "netns:1", "opt:1", "tool:1", "worker:1"])
    #expect(try explicitPull(services, services: ["app", "worker"]).images.count == 2)
}

@Test func composeExplicitPullForcesTimedAndLatestReferencesAndHonorsDigestPins() throws {
    let pin = "alpine:latest@sha256:" + String(repeating: "a", count: 64)
    let pinned = "alpine@sha256:" + String(repeating: "b", count: 64)
    let services: JSON = [
        "unset": ["image": "unset:1"], "always": ["image": "always:1", "pull_policy": "always"],
        "daily": ["image": "daily:1", "pull_policy": "daily"],
        "weekly": ["image": "weekly:1", "pull_policy": "weekly"],
        "timed": ["image": "timed:1", "pull_policy": "every_12h"],
        "missing": ["image": "explicit:1", "pull_policy": "missing"],
        "bare": ["image": "bare", "pull_policy": "missing"],
        "latest": ["image": "alpine:latest", "pull_policy": "missing"],
        "pinned": ["image": .string(pinned), "pull_policy": "missing"],
        "tagged-pin": ["image": .string(pin), "pull_policy": "if_not_present"],
        "never": ["image": "never:1", "pull_policy": "never"],
        "build": ["image": "build:1", "build": ["context": "/tmp"], "pull_policy": "build"],
    ]
    let images = try explicitPull(services).images
    #expect(Set(images.filter(\.onlyIfMissing).map(\.reference)) == ["explicit:1", pinned, pin])
    #expect(
        Set(images.filter { !$0.onlyIfMissing }.map(\.reference)) == [
            "unset:1", "always:1", "daily:1", "weekly:1", "timed:1", "bare", "alpine:latest",
        ])
    #expect(try explicitPull(services, services: ["never"], policy: "always").images.first?.onlyIfMissing == false)
    #expect(try explicitPull(services, services: ["weekly"], policy: "missing").images.first?.onlyIfMissing == true)
}

@Test func composeExplicitPullDeduplicatesAliasesWithForcePrecedencePerPlatform() throws {
    let services: JSON = [
        "a": ["image": "alpine:3.22", "pull_policy": "missing"],
        "b": ["image": "docker.io/library/alpine:3.22", "pull_policy": "always"],
        "c": ["image": "alpine:3.22", "platform": "linux/amd64", "pull_policy": "missing"],
    ]
    let images = try explicitPull(services).images
    #expect(images.count == 2)
    #expect(images.first { $0.platform == "linux/arm64" }?.onlyIfMissing == false)
    #expect(images.first { $0.platform == "linux/amd64" }?.onlyIfMissing == true)
}

@Test func composeExplicitPullHandlesBuildableAndHookImagesWithoutStartingServices() throws {
    let services: JSON = [
        "worker": [
            "image": "worker:1", "build": ["context": "/tmp"], "pull_policy": "build", "platform": "linux/amd64",
            "pre_start": [["image": "worker:1"], ["image": "prepare:1"], ["image": "prepare:1"]],
        ],
        "dual": ["image": "published:1", "build": ["context": "/tmp"]],
        "provider": ["image": "provider:1", "provider": ["type": "example"]],
    ]
    #expect(throws: APIError.self) { try explicitPull(services) }
    let hooks = try explicitPull(services, services: ["worker", "dual"], ignoreBuildable: true).images
    #expect(hooks.count == 1 && hooks[0].reference == "prepare:1" && hooks[0].onlyIfMissing)
    #expect(hooks.first?.platform == "linux/arm64")
    #expect(try explicitPull(services, services: ["dual"]).images.first?.reference == "published:1")
}
