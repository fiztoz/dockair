import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeServiceInitPreservesTrueFalseAndOmission() async throws {
    let model: JSON = [
        "name": "initcheck",
        "services": [
            "wrapped": ["image": "alpine", "init": true], "direct": ["image": "alpine", "init": false],
            "ordinary": ["image": "alpine"],
        ],
    ]
    let input = Pipe()
    defer { try? input.fileHandleForReading.close() }
    try input.fileHandleForWriting.write(contentsOf: model.data())
    try input.fileHandleForWriting.close()
    let compose = ProcessRunner(
        binary: try executablePath("docker-compose"),
        environment: ["DOCKER_CONFIG": "/var/empty", "DOCKER_HOST": "unix:///dev/null/disabled.sock"])
    let data = try await compose.checked(["-f", "-", "config", "--format", "json"], stdin: input.fileHandleForReading)
    let services = try ComposeProject(config: data).services
    let hosts = Dictionary(uniqueKeysWithValues: services.map { ($0.name, $0.config["HostConfig"]) })
    #expect(hosts["wrapped"]?["Init"] == true)
    #expect(hosts["direct"]?["Init"] == false)
    #expect(hosts["ordinary"]?.object["Init"] == nil)
    var malformed = try JSON.decode(data)
    malformed["services"]["wrapped"]["init"] = "yes"
    #expect(throws: APIError.self) { try ComposeProject(config: malformed.data()) }
}

@Test func composeEmptyProcessArraysStayDistinctFromOmittedDefaults() throws {
    var model: JSON = ["name": "argv", "services": ["app": ["image": "node", "network_mode": "none"]]]
    func config() throws -> JSON { try #require(ComposeProject(config: model.data()).services.first?.config) }
    let original = try config()
    #expect(original["Cmd"] == .null && original["Entrypoint"] == .null)
    model["services"]["app"]["entrypoint"] = []
    let cleared = try config()
    #expect(cleared["Entrypoint"] == [] && cleared["Cmd"] == .null)
    model["services"]["app"]["entrypoint"] = ["node", "-i"]
    model["services"]["app"]["command"] = []
    let interactive = try config()
    #expect(interactive["Entrypoint"] == ["node", "-i"] && interactive["Cmd"] == [])
}

@Test func composeDeployLimitsUseTheSameResourcesAsServiceLimits() throws {
    var model: JSON = [
        "name": "limits",
        "services": ["app": ["image": "node", "network_mode": "none", "cpus": 2, "mem_limit": "402653184"]],
    ]
    func host() throws -> JSON {
        try #require(ComposeProject(config: model.data()).services.first?.config)["HostConfig"]
    }
    let original = try host()
    #expect(original["NanoCpus"] == 2_000_000_000 && original["Memory"] == 402_653_184)
    model["services"]["app"]["deploy"] = ["resources": ["limits": ["cpus": 2, "memory": "402653184"]]]
    #expect(try host() == original)
    model["services"]["app"]["cpus"] = .null
    model["services"]["app"]["mem_limit"] = .null
    #expect(try host() == original)
    model["services"]["app"]["cpus"] = 1
    #expect(throws: APIError.self) { try host() }
    model["services"]["app"]["cpus"] = .null
    for unsupported: JSON in [
        ["limits": ["cpus": .number(1.5)]], ["limits": ["memory": "nonsense"]], ["limits": ["pids": 10]],
        ["reservations": ["memory": "134217728"]], ["limits": true],
    ] {
        model["services"]["app"]["deploy"]["resources"] = unsupported
        #expect(throws: APIError.self) { try host() }
    }
}

@Test func composeSharedVolumeSelectionCountsOnlyOverlappingServiceConsumers() throws {
    func mount(_ source: String, at target: String) -> JSON {
        ["type": "volume", "source": .string(source), "target": .string(target)]
    }
    let common: [JSON] = ["shared", "extdisk", "dir", "external"].map { mount($0, at: "/" + $0) }
    let writer: JSON = [
        "image": "alpine", "network_mode": "none",
        "volumes": .array(common + [mount("solo", at: "/one"), mount("solo", at: "/two")]),
    ]
    let reader: JSON = [
        "image": "alpine", "network_mode": "none",
        "volumes": .array(common + [["type": "volume", "target": "/scratch"]]),
    ]
    var selected: JSON = [
        "name": "sharing",
        "services": ["writer": writer],
        "volumes": [
            "shared": ["name": "custom_name", "driver": "local"], "solo": ["name": "sharing_solo"],
            "extdisk": ["name": "sharing_disk", "driver_opts": ["type": "ext4"]],
            "dir": ["name": "sharing_dir", "driver_opts": ["type": "directory"]],
            "external": ["name": "other_project", "external": true],
        ],
    ]
    var active = selected
    active["services"]["reader"] = reader
    #expect(try ComposeProject(config: selected.data()).sharedVolumeKeys.isEmpty)
    let targeted = try ComposeProject(config: selected.data(), volumeUsageConfigs: [active.data()])
    #expect(targeted.services.map(\.name) == ["writer"])
    #expect(targeted.sharedVolumeKeys == ["shared"])
    #expect(try ComposeProject(config: active.data()).sharedVolumeKeys == ["shared"])

    // A named profile target can be present only in the targeted model.
    selected["services"] = ["reader": reader]
    active["services"] = ["writer": writer]
    #expect(
        try ComposeProject(config: selected.data(), volumeUsageConfigs: [active.data()]).sharedVolumeKeys == ["shared"])
    active["volumes"]["shared"]["name"] = "different_instance"
    #expect(throws: APIError.self) { try ComposeProject(config: selected.data(), volumeUsageConfigs: [active.data()]) }
}

@Test func composeSharedVolumeSelectionKeepsSequentialJobsOnAutomaticStorage() throws {
    let consumer: JSON = [
        "image": "alpine", "network_mode": "none",
        "volumes": [["type": "volume", "source": "data", "target": "/data"]],
    ]
    var model: JSON = [
        "name": "jobs", "volumes": ["data": ["name": "jobs_data"]],
        "services": ["init": consumer, "database": consumer],
    ]
    model["services"]["database"]["depends_on"] = ["init": ["condition": "service_completed_successfully"]]
    #expect(try ComposeProject(config: model.data()).sharedVolumeKeys.isEmpty)
    model["services"]["gate"] = [
        "image": "alpine", "network_mode": "none",
        "depends_on": ["init": ["condition": "service_completed_successfully"]],
    ]
    model["services"]["database"]["depends_on"] = ["gate": ["condition": "service_started"]]
    #expect(try ComposeProject(config: model.data()).sharedVolumeKeys.isEmpty)
    model["services"]["gate"]["depends_on"]["init"]["condition"] = "service_healthy"
    #expect(try ComposeProject(config: model.data()).sharedVolumeKeys == ["data"])
    // A completion edge does not imply an earlier, still-running ancestor has exited.
    model["services"]["database"]["depends_on"]["gate"]["condition"] = "service_completed_successfully"
    #expect(try ComposeProject(config: model.data()).sharedVolumeKeys == ["data"])
}

@Test func composeNetworkPrioritySelectsTheDockerPrimaryIndependentlyOfTheGateway() throws {
    var model: JSON = [
        "name": "demo",
        "networks": ["a": ["name": "z-net"], "b": ["name": "a-net"]],
        "services": ["app": ["image": "alpine", "networks": ["a": [:], "b": [:]]]],
    ]
    func selection() throws -> [String] {
        let config = try #require(ComposeProject(config: model.data()).services.first?.config)
        let primary = config["HostConfig"]["NetworkMode"].string
        let record = ContainerRecord(
            id: "id", name: "app", runtimeName: "app", created: "", config: config, platform: "", mounts: [])
        return [primary] + containerNetworkOrder(record, primary: primary)
    }
    #expect(try selection() == ["z-net", "z-net", "a-net"])
    model["services"]["app"]["networks"]["b"] = ["gw_priority": 10]
    #expect(try selection() == ["z-net", "a-net", "z-net"])
    model["services"]["app"]["networks"]["a"] = ["gw_priority": 10]
    #expect(try selection() == ["z-net", "a-net", "z-net"])
    model["services"]["app"]["networks"]["a"] = ["gw_priority": -2]
    model["services"]["app"]["networks"]["b"] = ["gw_priority": -1]
    #expect(try selection() == ["z-net", "a-net", "z-net"])
    model["services"]["app"]["networks"]["a"] = ["priority": -2, "gw_priority": 1]
    model["services"]["app"]["networks"]["b"] = ["priority": -1]
    #expect(try selection() == ["a-net", "z-net", "a-net"])
    model["services"]["app"]["networks"]["b"] = ["gw_priority": "10"]
    #expect(throws: APIError.self) { try selection() }
    model["services"]["app"]["networks"]["b"] = ["priority": true]
    #expect(throws: APIError.self) { try selection() }
}

@Test func composeNetworkPriorityAssignsTheServiceMACToTheHighestPriorityEndpoint() throws {
    let first = "02:ff:fe:00:00:01"
    let second = "02:ff:fe:00:00:02"
    var model: JSON = [
        "name": "demo", "networks": ["a": ["name": "z-net"], "b": ["name": "a-net"]],
        "services": [
            "app": [
                "image": "alpine", "mac_address": .string(first),
                "networks": ["a": ["mac_address": .string(second), "gw_priority": 10], "b": ["priority": 1]],
            ]
        ],
    ]
    func endpoints() throws -> JSON {
        try #require(ComposeProject(config: model.data()).services.first).config["NetworkingConfig"]["EndpointsConfig"]
    }
    #expect(try endpoints()["a-net"]["MacAddress"] == .string(first))
    #expect(try endpoints()["z-net"]["MacAddress"] == .string(second))
    model["services"]["app"]["networks"]["b"]["mac_address"] = .string(first)
    #expect(try endpoints()["a-net"]["MacAddress"] == .string(first))
    model["services"]["app"]["networks"]["b"]["mac_address"] = .string(second)
    #expect(throws: APIError.self) { try endpoints() }
    model["services"]["app"]["networks"]["b"]["mac_address"] = .null
    model["services"]["app"]["mac_address"] = "invalid"
    #expect(throws: APIError.self) { try endpoints() }
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeProjectTranslatesCanonicalDNSExample() async throws {
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let compose = ProcessRunner(
        binary: try executablePath("docker-compose"),
        environment: ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("COMPOSE_") })
    let canonical = try await compose.checked([
        "-f", repository.appendingPathComponent("examples/compose-dns/compose.yaml").path, "-p", "model-dns",
        "config", "--format", "json",
    ])
    let project = try ComposeProject(config: canonical)
    #expect(project.name == "model-dns")
    #expect(project.networks == ["default": "model-dns_default"])
    #expect(project.services.map(\.name) == ["web", "reader"])
    let web = try #require(project.services.first)
    #expect(web.image == "python:3.12-alpine")
    #expect(
        web.config["HostConfig"] == [
            "Memory": 268_435_456, "NanoCpus": 1_000_000_000, "NetworkMode": "model-dns_default",
        ])
    #expect(
        web.config["NetworkingConfig"]["EndpointsConfig"]["model-dns_default"]["Aliases"] == ["api.internal", "web"])
    #expect(web.config["Healthcheck"]["Interval"] == 1_000_000_000)
    #expect(web.config["Cmd"].strings.first == "sh")
    #expect(project.services.last?.dependencies == ["web": "service_healthy"])
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeProjectPreservesOpossumContainerNames() async throws {
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let compose = ProcessRunner(
        binary: try executablePath("docker-compose"),
        environment: ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("COMPOSE_") })
    let file = repository.appendingPathComponent("examples/compose-opossum/docker-compose.yml").path
    let canonical = try await compose.checked(["-f", file, "-p", "opossum", "config", "--format", "json"])
    let project = try ComposeProject(config: canonical)
    #expect(Set(project.services.map(\.containerName)) == ["gateway", "api", "postgres", "cache"])
    for service in project.services {
        #expect(service.containerName == service.name)
        #expect(
            service.config["NetworkingConfig"]["EndpointsConfig"]["opossum_default"]["Aliases"] == [
                .string(service.name)
            ])
    }
    let api = try #require(project.services.first { $0.name == "api" })
    #expect(api.dependencies == ["postgres": "service_started", "cache": "service_started"])
    #expect(api.config["Cmd"].strings == ["python3", "-B", "-u", "/app/app.py"])
    #expect(api.config["Env"].strings.contains("PGHOST=postgres"))
    #expect(api.config["Env"].strings.contains("REDIS_HOST=cache"))
    let files = api.config["HostConfig"]["Mounts"].array
    #expect(Set(files.map { $0["Target"].string }) == ["/app/app.py", "/app/stackdb.py"])
    #expect(files.allSatisfy { $0["ReadOnly"].bool && FileManager.default.isReadableFile(atPath: $0["Source"].string) })
    let gateway = try #require(project.services.first { $0.name == "gateway" })
    #expect(gateway.dependencies == ["api": "service_healthy"])
    #expect(project.volumes == ["postgres-data": "opossum_postgres-data", "redis-data": "opossum_redis-data"])
}

@Test func composeProjectRejectsInvalidOrCollidingContainerNames() throws {
    var model: JSON = [
        "name": "demo",
        "services": [
            "reader": ["image": "alpine", "network_mode": "none"],
            "api": ["image": "alpine", "network_mode": "none"],
        ],
    ]
    for invalidName: JSON in [true, "", "x", "/custom", "demo-reader-1", "DEMO-reader-1-next"] {
        model["services"]["api"]["container_name"] = invalidName
        #expect(throws: APIError.self) { try ComposeProject(config: model.data()) }
    }
    model["services"]["api"]["container_name"] = "api"
    model["services"]["reader"]["container_name"] = "API-next"
    #expect(throws: APIError.self) { try ComposeProject(config: model.data()) }
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeProjectPreservesDollarsFromTheComposePlugin() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let yaml = """
        services:
          app:
            image: alpine
            network_mode: none
            command: ["sh", "-c", 'echo "$$REVISION" "$$$$"']
            environment:
              AMOUNT: '$$20'
              FROM_HOST: '${DOCKAIR_TEST_DOLLAR}'
              'example$key': 'price $$20'
            healthcheck:
              test: ["CMD-SHELL", 'test -n "$${REVISION}"']
        """
    let file = URL(fileURLWithPath: directory + "/compose.yaml")
    try Data(yaml.utf8).write(to: file)
    var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("COMPOSE_") }
    env["DOCKAIR_TEST_DOLLAR"] = "value$inner$$end"
    let compose = ProcessRunner(binary: try executablePath("docker-compose"), environment: env)
    let rendered = try await compose.checked(["-p", "dollars", "-f", file.path, "config", "--format", "json"])
    let project = try ComposeProject(config: rendered)
    let config = try #require(project.services.first).config
    #expect(config["Cmd"].strings == ["sh", "-c", #"echo "$REVISION" "$$""#])
    #expect(config["Env"].strings.contains("AMOUNT=$20"))
    #expect(config["Env"].strings.contains("FROM_HOST=value$inner$$end"))
    #expect(config["Env"].strings.contains("example$key=price $20"))
    #expect(config["Healthcheck"]["Test"].strings == ["CMD-SHELL", #"test -n "${REVISION}""#])
}

@Test func composeProjectRejectsUnexecutableDefinitionsBeforeCreatingResources() throws {
    let service: JSON = ["image": "alpine", "networks": ["default": nil]]
    let baseline: JSON = [
        "name": "model", "networks": ["default": ["name": "model_default"]], "services": ["cache": service],
    ]
    let edge: JSON = ["condition": "service_started", "required": true]
    var project = baseline
    project["services"]["cache"]["depends_on"] = ["missing": edge]
    #expect(throws: APIError.self) { try ComposeProject(config: project.data()) }
    project["services"]["missing"] = service
    project["services"]["missing"]["depends_on"] = ["cache": edge]
    #expect(throws: APIError.self) { try ComposeProject(config: project.data()) }
    project = baseline
    project["services"]["cache"]["privileged"] = true
    #expect(throws: APIError.self) { try ComposeProject(config: project.data()) }
    project = baseline
    project["networks"]["default"]["external"] = true
    #expect(try ComposeProject(config: project.data()).externalNetworks == ["model_default"])
    project["networks"]["default"]["driver"] = "bridge"
    #expect(throws: APIError.self) { try ComposeProject(config: project.data()) }
    project = baseline
    project["services"]["CACHE"] = service
    #expect(throws: APIError.self) { try ComposeProject(config: project.data()) }
    project = baseline
    project["networks"]["another"] = ["name": "MODEL_DEFAULT"]
    #expect(throws: APIError.self) { try ComposeProject(config: project.data()) }
    project = baseline
    project["volumes"] = ["a": ["name": "dataset"], "b": ["name": "Dataset"]]
    #expect(throws: APIError.self) { try ComposeProject(config: project.data()) }
}

@Test func composeProjectTranslatesBindSourceCreationAndChecksOptions() throws {
    func config(_ mounts: [JSON]) throws -> ComposeProject {
        let model: JSON = [
            "name": "bindproj", "volumes": ["cache": ["name": "bindproj_cache"]],
            "services": ["app": ["image": "alpine", "network_mode": "none", "volumes": .array(mounts)]],
        ]
        return try ComposeProject(config: model.data())
    }
    let bind: JSON = ["type": "bind", "source": "/tmp/work space", "target": "/work", "read_only": true, "bind": [:]]
    var strict = bind
    strict["target"] = "/config"
    strict["bind"] = ["create_host_path": false, "selinux": "z"]
    let volume: JSON = ["type": "volume", "source": "cache", "target": "/cache"]
    let mounts = try #require(config([bind, strict, volume]).services.first).config["HostConfig"]["Mounts"].array
    #expect(mounts[0]["Type"] == "bind" && mounts[0]["Source"] == "/tmp/work space" && mounts[0]["ReadOnly"] == true)
    #expect(mounts[0]["BindOptions"]["CreateMountpoint"] == true)
    #expect(mounts[1]["BindOptions"]["CreateMountpoint"] == false)
    #expect(mounts[2]["Source"] == "bindproj_cache" && mounts[2]["BindOptions"] == .null)
    var invalidMount = strict
    invalidMount["target"] = "/work/../work"
    #expect(throws: APIError.self) { try config([bind, invalidMount]) }
    for options: JSON in [["propagation": "rshared"], ["create_host_path": "false"], ["selinux": "invalid"]] {
        invalidMount = bind
        invalidMount["bind"] = options
        #expect(throws: APIError.self) { try config([invalidMount]) }
    }
    invalidMount = bind
    invalidMount["source"] = "relative"
    #expect(throws: APIError.self) { try config([invalidMount]) }
}

@Test func composeProjectTranslatesPublishedAndExposedPortsOnBuiltInBridge() throws {
    var app: JSON = [
        "image": "alpine", "network_mode": "bridge", "expose": ["9010-9011/udp", "8081"],
        "ports": [
            ["target": 80, "host_ip": "127.0.0.1", "mode": "ingress", "name": "dev", "app_protocol": "http"],
            ["target": 53, "protocol": "udp", "published": "1153", "mode": "host"],
            ["target": 80, "published": "8180"],
        ],
    ]
    func create(_ app: JSON) throws -> JSON {
        let project: JSON = ["name": "bridge", "services": ["app": app]]
        return try #require(ComposeProject(config: project.data()).services.first).config
    }
    let body = try create(app)
    #expect(body["HostConfig"]["NetworkMode"] == "bridge")
    #expect(body["NetworkingConfig"] == .null)
    #expect(Set(body["ExposedPorts"].object.keys) == Set(["80/tcp", "53/udp", "9010/udp", "9011/udp", "8081/tcp"]))
    #expect(
        body["HostConfig"]["PortBindings"]["80/tcp"]
            == [["HostPort": "", "HostIp": "127.0.0.1"], ["HostPort": "8180"]])
    #expect(body["HostConfig"]["PortBindings"]["53/udp"] == [["HostPort": "1153"]])
    app["network_mode"] = "none"
    #expect(throws: APIError.self) { try create(app) }
    app["network_mode"] = "bridge"
    for port: JSON in [
        ["target": 80, "published": "1000-1100"], ["target": 80, "host_ip": "::1"],
        ["target": 80, "protocol": "sctp"], ["target": 65536], ["target": 80, "mode": "unknown"],
    ] {
        app["ports"] = .array([port])
        #expect(throws: APIError.self) { try create(app) }
    }
    app["ports"] = []
    for value in ["", "0", "65536", "82-80", "80-81-82", "8/", "8/tcp/udp"] {
        app["expose"] = .strings([value])
        #expect(throws: APIError.self) { try create(app) }
    }
}
