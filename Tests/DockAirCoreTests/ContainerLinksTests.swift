import Foundation
import Testing

@testable import DockAirCore

private let n8nLinks: JSON = [
    "workflow-postgres-1:postgres", "workflow-postgres-1:postgres-1", "workflow-postgres-1:workflow-postgres-1",
]

@Test func composeServiceLinksRetainTheExplicitHealthEdgeAndGenerateDockerWireNames() throws {
    var model: JSON = [
        "name": "workflow", "networks": ["default": ["name": "workflow_default"]],
        "services": [
            "postgres": ["image": "alpine:3.22", "networks": ["default": .null]],
            "n8n": [
                "image": "alpine:3.22", "networks": ["default": .null], "links": ["postgres"],
                "depends_on": ["postgres": ["condition": "service_healthy", "required": true]],
            ],
        ],
    ]
    let project = try ComposeProject(config: model.data())
    #expect(project.services.map(\.name) == ["postgres", "n8n"])
    let app = try #require(project.services.last)
    #expect(app.dependencies["postgres"] == "service_healthy")
    #expect(app.dependencyRules["postgres"]?.restart == false)
    #expect(app.config["HostConfig"]["Links"] == n8nLinks)
    #expect(app.config["NetworkingConfig"]["EndpointsConfig"]["workflow_default"]["Links"] == n8nLinks)
    #expect(app.containerConfig(index: 2)["HostConfig"]["Links"].strings.contains("workflow-postgres-1:postgres-2"))
    model["services"]["n8n"]["depends_on"] = [:]
    let implicit = try #require(ComposeProject(config: model.data()).services.last)
    #expect(implicit.dependencyRules["postgres"]?.restart == true)
    #expect(implicit.dependencies["postgres"] == "service_started")

    let good = model
    for change: (inout JSON) -> Void in [
        { $0["services"]["n8n"]["links"] = [42] },
        { $0["services"]["n8n"]["links"] = ["foreign"] },
        { $0["services"]["n8n"]["links"] = ["postgres:bad name"] },
        { $0["services"]["n8n"]["links"] = ["n8n"] },
        { $0["services"]["postgres"]["networks"] = [:] },
        { $0["services"]["postgres"]["links"] = ["n8n"] },
    ] {
        var invalid = good
        change(&invalid)
        #expect(throws: APIError.self) { try ComposeProject(config: invalid.data()) }
    }
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeServiceLinksDockerClientCreatesAndInspectsBothLinkFields() async throws {
    try await withComposeRecreationFixture { directory, store, _, gateway, socket in
        let file = directory + "/compose.yaml"
        try Data(
            """
            services:
              postgres:
                image: alpine:3.22
              n8n:
                image: alpine:3.22
                links: [postgres]
            """.utf8
        ).write(to: URL(fileURLWithPath: file))
        let docker = ProcessRunner(
            binary: try executablePath("docker-compose"),
            environment: [
                "DOCKER_HOST": "unix://" + socket, "DOCKER_CONFIG": directory, "PATH": "/usr/bin:/bin",
            ])
        let args = ["-p", "workflow", "-f", file]
        _ = try await docker.checked(args + ["create", "--no-build", "--pull", "never"])
        let app = try store.container("workflow-n8n-1")
        #expect(app.serviceLinks?.count == 3)
        let response = await gateway.handle(try Request(method: "GET", uri: "/containers/\(app.id)/json"))
        let inspected = try JSON.decode(response.body)
        #expect(inspected["HostConfig"]["Links"] == n8nLinks)
        #expect(inspected["NetworkSettings"]["Networks"]["workflow_default"]["Links"] == n8nLinks)

        let original = app.config
        let invalidRequests: [(String, (inout JSON) -> Void)] = [
            ("same Compose project", { $0["Labels"]["com.docker.compose.project"] = "different" }),
            ("must match", { $0["HostConfig"]["Links"] = ["another:peer"] }),
            ("must match", { $0["NetworkingConfig"]["EndpointsConfig"]["workflow_default"]["Links"] = .null }),
            ("mismatched NetworkMode", { $0["HostConfig"]["NetworkMode"] = "bridge" }),
            ("one shared", { $0["NetworkingConfig"]["EndpointsConfig"]["other"] = [:] }),
            (
                "same Compose project",
                {
                    $0["HostConfig"]["Links"] = ["missing:db"]
                    $0["NetworkingConfig"]["EndpointsConfig"]["workflow_default"]["Links"] = ["missing:db"]
                }
            ),
        ]
        for (expected, change) in invalidRequests {
            var bad = original
            change(&bad)
            let response = await gateway.handle(
                try Request(method: "POST", uri: "/containers/create?name=bad-link", body: bad.data()))
            #expect(response.status >= 400)
            #expect(try JSON.decode(response.body)["message"].string.contains(expected))
            #expect(store.snapshot().containers.count == 2)
        }
        _ = try await docker.checked(args + ["down"])
        #expect(store.snapshot().containers.isEmpty)
    }
}
