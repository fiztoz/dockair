import Foundation
import Synchronization
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil && (try? executablePath("docker-buildx")) != nil))
func composeBuildContextsUseOneBakeSolveForTransitiveRecipesAndNoRuntimeDependencies() async throws {
    let directory = URL(fileURLWithPath: try temporaryDirectory())
    defer { try? FileManager.default.removeItem(at: directory) }
    let composeFile = directory.appendingPathComponent("compose.json")
    let definitions: JSON = [
        "app": [
            "image": "demo/consumer", "depends_on": ["runtime"],
            "build": [
                "context": ".", "network": "none", "provenance": false,
                "privileged": true, "entitlements": ["security.insecure"],
                "additional_contexts": [
                    "first=service:seed.v1", "assets=./assets", "published=docker-image://example.invalid/external:v1",
                ],
            ],
        ],
        "seed.v1": [
            "profiles": ["builds"], "build": ["context": ".", "additional_contexts": ["parent": "service:seed_v1"]],
        ],
        "seed_v1": [
            "profiles": ["another"],
            "build": ["context": ".", "dockerfile_inline": "FROM scratch\nENV X=$${VALUE}\n", "network": "host"],
        ],
        "runtime": ["build": "./not-a-build-context"], "unrelated": ["build": "./unused"],
    ]
    try JSON.object(["services": definitions]).data().write(to: composeFile)
    var env = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("COMPOSE_") && !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("BUILDX_")
    }
    env["DOCKER_HOST"] = "unix:///dev/null/disabled.sock"
    let plugin = ProcessRunner(binary: try executablePath("docker-compose"), environment: env)
    let args = ["-f", composeFile.path, "-p", "contextdemo"]
    let selected = try await plugin.checked(args + ["config", "--format", "json", "--", "app"])
    let all = try await plugin.checked(args + ["--profile", "*", "config", "--no-env-resolution", "--format", "json"])
    var runtime = try ComposeProject(config: selected)
    #expect(runtime.needsBuildProviders && Set(runtime.services.map(\.name)) == ["app", "runtime"])
    try runtime.includeBuildProviders(from: all)
    #expect(Set(runtime.buildProviders.map(\.name)) == ["seed.v1", "seed_v1"])
    let project = try ComposeProject.buildProject(config: all, names: ["app"])
    #expect(Set(project.services.map(\.name)) == ["app", "seed.v1", "seed_v1"])

    let compose = ComposeOrchestrator(project: project, socket: "/dev/null/disabled.sock", builder: "project-worker")
    let raw = Mutex([(args: [String], input: Data?)]())
    _ = try await compose.prepareImages(
        existing: [:], mode: .always, buildsOnly: true, services: project.services.filter { $0.name == "app" }
    ) { args, input in raw.withLock { $0.append((args, input)) } }
    let calls = raw.withLock { $0 }
    try #require(calls.count == 1)
    let job = calls[0]
    #expect(job.args.starts(with: ["buildx", "bake", "--builder", "project-worker", "--file", "-"]))
    #expect(job.args.filter { $0 == "security.insecure" }.count == 1 && job.args.contains("network.host"))
    let optionsEnd = try #require(job.args.firstIndex(of: "--"))
    let names = Array(job.args.suffix(from: optionsEnd + 1))
    #expect(names == ["app", "seed_v1", "seed_v1_"])
    let path = directory.appendingPathComponent("bake.json")
    try #require(job.input).write(to: path)
    let buildx = ProcessRunner(binary: try executablePath("docker-buildx"), environment: env)
    let parsed = try JSON.decode(try await buildx.checked(["bake", "--print", "-f", path.path, "--"] + names))
    let app = parsed["target"]["app"]
    #expect(app["contexts"]["first"] == "target:seed_v1")
    #expect(app["contexts"]["published"] == "docker-image://example.invalid/external:v1")
    #expect(app["contexts"]["assets"].string == directory.appendingPathComponent("assets").path)
    #expect(app["tags"] == ["demo/consumer"] && app["network"] == "none")
    #expect(parsed["target"]["seed_v1"]["contexts"]["parent"] == "target:seed_v1_")
    // Bake prints an interpolatable file; it re-escapes the literal dollar when serializing it.
    #expect(parsed["target"]["seed_v1_"]["dockerfile-inline"] == "FROM scratch\nENV X=$${VALUE}\n")
    #expect(Set(parsed["target"].object.keys) == Set(names))
    let stock = try JSON.decode(try await plugin.checked(args + ["build", "--print", "app"]))
    let generated = try JSON.decode(try #require(job.input))
    for name in names {
        // Compose --print shows each target's own grants, before Buildx adds linked targets' requirements.
        #expect(generated["target"][name]["entitlements"].strings == stock["target"][name]["entitlements"].strings)
    }
    #expect(Set(stock["group"]["default"]["targets"].strings) == Set(names))
    #expect(parsed["target"]["seed_v1_"]["dockerfile-inline"] == stock["target"]["seed_v1_"]["dockerfile-inline"])
}

@Test func composeBuildContextsRejectInvalidServiceEdgesBeforeBuildAndForwardExternalContextsDirectly() async throws {
    let context: JSON = ["context": "/checkout"]
    func service(_ ref: String?) -> JSON {
        var build = context
        if let ref { build["additional_contexts"] = ["input": .string(ref)] }
        return ["build": build, "network_mode": "none"]
    }
    for definitions: JSON in [
        ["app": service("service:missing")],
        ["app": service("service:base"), "base": ["image": "alpine", "network_mode": "none"]],
        ["app": service("service:base"), "base": service("service:app")],
    ] {
        let project = try ComposeProject(config: JSON.object(["name": "bad", "services": definitions]).data())
        let engine = ComposeOrchestrator(project: project, socket: "/dev/null/disabled.sock")
        await #expect(throws: APIError.self) {
            _ = try await engine.prepareImages(existing: [:], mode: .always, buildsOnly: true) { _, _ in
                Issue.record("a Docker operation ran for an invalid build graph")
            }
        }
    }
    let external = service("docker-image://alpine:3.22")
    let model: JSON = ["name": "scoped", "services": ["app": external, "unused": service("service:missing")]]
    let project = try ComposeProject(config: model.data())
    let engine = ComposeOrchestrator(project: project, socket: "/dev/null/disabled.sock")
    let selected = project.services.filter { $0.name == "app" }
    let raw = Mutex([[String]]())
    _ = try await engine.prepareImages(existing: [:], mode: .always, buildsOnly: true, services: selected) {
        args, data in
        #expect(data == nil)
        raw.withLock { $0.append(args) }
    }
    let commands = raw.withLock { $0 }
    try #require(commands.count == 1)
    #expect(commands[0].prefix(2) == ["buildx", "build"])
    #expect(commands[0].contains("input=docker-image://alpine:3.22"))
}
