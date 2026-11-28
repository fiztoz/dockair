import Foundation
import Testing

@testable import DockAirCore

@Test func composeReplicaModelResolvesCountsNamesPortsAndSharedVolumes() throws {
    var model: JSON = [
        "name": "my-project",
        "volumes": ["data": ["name": "owned_data"]],
        "services": [
            "web-app": [
                "image": "alpine", "network_mode": "bridge", "scale": 2,
                "deploy": ["replicas": 2, "mode": "replicated", "resources": [:], "placement": [:]],
                "ports": [["target": 80]], "volumes": [["type": "volume", "source": "data", "target": "/data"]],
            ]
        ],
    ]
    func project(_ overrides: [String: Int] = [:]) throws -> ComposeProject {
        try ComposeProject(config: model.data(), scaleOverrides: overrides)
    }
    let parsed = try project()
    let web = try #require(parsed.services.first)
    #expect(web.replicas == 2 && !web.hasCustomContainerName)
    #expect(web.instanceName(1) == web.containerName && web.instanceName(12) == "my-project-web-app-12")
    try web.validateReplicaPlacement()
    #expect(parsed.sharedVolumeKeys == ["data"])
    let zero = try project(["web-app": 0])
    #expect(zero.services.first?.replicas == 0 && zero.sharedVolumeKeys.isEmpty)
    #expect(try project(["web-app": 1]).sharedVolumeKeys.isEmpty)
    #expect(throws: APIError.self) { try project(["unselected": 1]) }
    #expect(throws: APIError.self) { try project(["web-app": -1]) }

    model["services"]["web-app"]["ports"] = [["target": 80, "published": "8090"]]
    let fixed = try #require(try project().services.first)
    #expect(throws: APIError.self) { try fixed.validateReplicaPlacement() }
    try fixed.validateReplicaPlacement(count: 1)
    model["services"]["web-app"]["container_name"] = "my-server"
    #expect(throws: APIError.self) { try project() }
    let custom = try #require(try project(["web-app": 1]).services.first)
    #expect(custom.hasCustomContainerName && custom.instanceName(1) == "my-server")
}

@Test func composeReplicaModelChecksNamesAndCountsWithoutExpandingReplicaRanges() throws {
    let basic: JSON = ["image": "alpine", "network_mode": "none"]
    var selected: JSON = ["name": "team", "services": ["api-worker": basic]]
    var all = selected
    let count = Int.max
    let many = ["api-worker": count]
    all["services"]["sidecar"] = basic
    all["services"]["sidecar"]["container_name"] = .string("TEAM-API-WORKER-\(count)-next")
    #expect(throws: APIError.self) {
        try ComposeProject(config: selected.data(), volumeUsageConfigs: [all.data()], scaleOverrides: many)
    }
    all["services"]["sidecar"]["container_name"] = "team-api-worker-02"
    let project = try ComposeProject(config: selected.data(), volumeUsageConfigs: [all.data()], scaleOverrides: many)
    #expect(project.services.count == 1)
    #expect(project.services.first?.instanceName(count) == "team-api-worker-\(count)")
    for invalidCount: JSON in [-1, true, "2", .number(1.5)] {
        selected["services"]["api-worker"]["scale"] = invalidCount
        #expect(throws: APIError.self) { try ComposeProject(config: selected.data()) }
    }
    selected["services"]["api-worker"]["scale"] = 2
    selected["services"]["api-worker"]["deploy"] = ["replicas": 1]
    #expect(throws: APIError.self) { try ComposeProject(config: selected.data()) }
    for unsupportedDeploy: JSON in [
        ["mode": "global"], ["resources": ["limits": ["cpus": "2"]]],
        ["placement": ["constraints": ["node.role==worker"]]],
        ["update_config": ["parallelism": 1]],
    ] {
        selected["services"]["api-worker"]["deploy"] = unsupportedDeploy
        #expect(throws: APIError.self) { try ComposeProject(config: selected.data()) }
    }
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeReplicaModelAcceptsTheCanonicalScaleAndDeployForms() async throws {
    let compose = ProcessRunner(binary: try executablePath("docker-compose"))
    let input = Pipe()
    try input.fileHandleForWriting.write(
        contentsOf: Data(
            """
            services:
              frontend:
                image: alpine
                scale: 3
              worker:
                image: alpine
                deploy:
                  replicas: 2
              disabled:
                image: alpine
                scale: 0
            """.utf8))
    try input.fileHandleForWriting.close()
    let canonical = try await compose.checked(
        ["-p", "replicas", "-f", "-", "config", "--format", "json"], stdin: input.fileHandleForReading)
    let project = try ComposeProject(config: canonical)
    #expect(
        Dictionary(uniqueKeysWithValues: project.services.map { ($0.name, $0.replicas) }) == [
            "frontend": 3, "worker": 2, "disabled": 0,
        ])
}

@Test(.enabled(if: (try? executablePath("docker")) != nil && (try? executablePath("docker-compose")) != nil))
func composeReplicaCLIOverridesNamedTargetsAndExecutesAtTheRequestedIndex() async throws {
    try await withReplicaFixture { store, _, gateway, socket in
        let directory = URL(fileURLWithPath: socket).deletingLastPathComponent()
        let file = directory.appendingPathComponent("compose.yaml")
        let model = Data(
            """
            services:
              worker:
                image: alpine
                network_mode: none
                profiles: [tools]
                volumes: [work:/data]
              peer:
                image: alpine
                network_mode: none
            volumes:
              work: {}
            """.utf8)
        try model.write(to: file)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let environment = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("COMPOSE_") && !$0.key.hasPrefix("DOCKER_")
        }
        let cli = ProcessRunner(
            binary: root.appendingPathComponent(".build/debug/dockair").path, environment: environment)
        let base = ["compose", "--socket", socket, "-p", "numbered"]
        let disk = base + ["-f", file.path]
        func pipe(_ data: Data) throws -> FileHandle {
            let input = Pipe()
            try input.fileHandleForWriting.write(contentsOf: data)
            try input.fileHandleForWriting.close()
            return input.fileHandleForReading
        }
        for bad in ["peer=3", "worker=-1", "worker=", "worker=1.5"] {
            let rejected = try await cli.run(disk + ["up", "-d", "--scale", bad, "worker"])
            #expect(rejected.code != 0)
            #expect(store.snapshot().containers.isEmpty && store.snapshot().volumes.isEmpty)
        }
        _ = try await cli.checked(
            base + ["-f", "-", "up", "-d", "--scale", "worker=0", "--scale", "worker=2", "worker"],
            stdin: pipe(model))
        #expect(Set(store.snapshot().containers.values.map(\.name)) == ["numbered-worker-1", "numbered-worker-2"])
        #expect(store.snapshot().volumes["numbered_work"]?["Options"] == ["type": "directory"])
        let first = try store.container("numbered-worker-1")
        let stopped = await gateway.handle(try Request(method: "POST", uri: "/containers/\(first.id)/stop"))
        try #require(stopped.status == 204)
        let message = Data("only replica two is running".utf8)
        let echoed = try await cli.run(
            disk + ["exec", "--index", "2", "-T", "worker", "fixture-echo"], stdin: pipe(message))
        #expect(echoed.code == 7 && echoed.stdout == message)
        for index in ["0", "1", "3"] {
            let rejected = try await cli.run(disk + ["exec", "--index", index, "-T", "worker", "true"])
            #expect(rejected.code != 0)
        }
        _ = try await cli.checked(disk + ["up", "-d", "--scale", "worker=0", "worker"])
        #expect(store.snapshot().containers.isEmpty && store.snapshot().volumes["numbered_work"] != nil)
        _ = try await cli.checked(disk + ["--profile", "tools", "down", "--volumes"])
        #expect(store.snapshot().volumes.isEmpty)
    }
}
