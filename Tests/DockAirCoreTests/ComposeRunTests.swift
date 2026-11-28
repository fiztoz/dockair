import Foundation
import Testing

@testable import DockAirCore

private func runProject(_ directory: String) throws -> ComposeProject {
    let data: JSON = [
        "name": "jobs", "networks": ["default": ["name": "jobs_default"]],
        "volumes": ["data": ["name": "jobs_data", "driver_opts": ["type": "directory"]]],
        "services": [
            "db": ["image": "alpine", "network_mode": "none", "pull_policy": "never"],
            "api": [
                "image": "alpine", "networks": ["default": ["aliases": ["backend"]]], "container_name": "jobs-server",
                "pull_policy": "never", "restart": "always", "depends_on": ["db": ["condition": "service_started"]],
                "entrypoint": ["runner"], "command": ["original", "--flag"],
                "environment": ["KEEP": "yes", "MODE": "base"],
                "user": "42", "working_dir": "/workspace",
                "ports": [["target": 8080, "published": "0", "host_ip": "127.0.0.1"]], "expose": ["9010"],
                "volumes": [
                    ["type": "volume", "source": "data", "target": "/data"],
                    ["type": "bind", "source": .string(directory), "target": "/workspace", "read_only": true],
                ],
            ],
        ],
    ]
    return try ComposeProject(config: data.data())
}

@Test func composeRunEntrypointUsesComposeShellwords() throws {
    var options = ComposeRunOptions()
    let cases: [(String, [String])] = [
        ("", []), (" \t\r\n", []), ("''", [""]),
        (
            #"/bin/sh -c 'printf "%s\n" "$1"' '' pre"two words"post"#,
            ["/bin/sh", "-c", #"printf "%s\n" "$1""#, "", "pretwo wordspost"]
        ),
        (#"echo a\ b "\"quoted\"" '\n' \n \t"#, ["echo", "a b", "\"quoted\"", #"\n"#, "\n", "\t"]),
        (
            #"show $VALUE `literal command` $(more 'text here') #literal"#,
            ["show", "$VALUE", "`literal command`", "$(more 'text here')", "#literal"]
        ),
        (#"args 'x|y' \; z '2'>ignored"#, ["args", "x|y", ";", "z", "2"]),
        ("args first 12>ignored", ["args", "first"]),
        ("args first 12x>ignored", ["args", "first", "12x"]),
        ("args left|right", ["args", "left"]),
        ("print a\u{00a0}b", ["print", "a\u{00a0}b"]),
    ]
    for (value, expected) in cases {
        try options.setEntrypoint(value)
        #expect(options.entrypoint == expected)
    }
    for malformed in ["trailing\\", "unmatched '", "unmatched \"", "echo `open", "f(x)", ")", "$(a (b))", #"\$(x)"#] {
        #expect(throws: APIError.self) { try options.setEntrypoint(malformed) }
    }
}

@Test func composeRunEntrypointDistinguishesAbsentEmptyAndExplicitCommand() throws {
    let project = try runProject("/tmp")
    let service = try #require(project.services.first { $0.name == "api" })
    var options = ComposeRunOptions()
    func processConfig() throws -> JSON {
        try ComposeOneOff(project: project, service: service, options: options).config
    }

    var config = try processConfig()
    #expect(config["Entrypoint"] == ["runner"] && config["Cmd"] == ["original", "--flag"])
    try options.setEntrypoint(#"/bin/sh -c 'id -u'"#)
    config = try processConfig()
    #expect(config["Entrypoint"] == ["/bin/sh", "-c", "id -u"] && config["Cmd"] == [])
    options.command = ["arg with spaces", "", "--entrypoint"]
    config = try processConfig()
    #expect(config["Entrypoint"] == ["/bin/sh", "-c", "id -u"] && config["Cmd"] == .strings(options.command))
    try options.setEntrypoint("")
    config = try processConfig()
    #expect(config["Entrypoint"] == [] && config["Cmd"] == .strings(options.command))
    options.command = []
    config = try processConfig()
    #expect(config["Entrypoint"] == [] && config["Cmd"] == [])
}

@Test func composeRunCreatesOneOffWithDependenciesAndProtectsItFromNormalLifecycle() async throws {
    try await withReplicaFixture { store, _, gateway, socket in
        let directory = URL(fileURLWithPath: socket).deletingLastPathComponent().path
        let engine = try ComposeOrchestrator(project: runProject(directory), socket: socket)
        var options = ComposeRunOptions()
        options.command = ["migrate", "argument with spaces", "--build"]
        options.environment = ["MODE": "task=value"]
        options.user = "1000:1000"
        options.workdir = "/tmp"
        let id = try await engine.prepareOneOff(service: "api", options: options)
        let job = try store.container(id)
        let labels = job.config["Labels"]
        let slug = labels["com.docker.compose.slug"].string
        #expect(slug.count == 64 && job.name == "jobs-api-run-" + slug.prefix(12))
        #expect(labels["com.docker.compose.oneoff"] == "True")
        #expect(labels["com.docker.compose.project"] == "jobs" && labels["com.docker.compose.service"] == "api")
        #expect(labels["com.dockair.compose.replica"] == .null)
        #expect(try await engine.runningContainerID(for: "db") == store.container("jobs-db-1").id)
        #expect(throws: APIError.self) { try store.container("jobs-server") }
        #expect(job.config["Cmd"] == .strings(options.command) && job.config["Entrypoint"] == ["runner"])
        #expect(Set(job.config["Env"].strings).isSuperset(of: ["KEEP=yes", "MODE=task=value"]))
        #expect(!job.config["Env"].strings.contains("MODE=base"))
        #expect(job.config["User"] == "1000:1000" && job.config["WorkingDir"] == "/tmp")
        #expect(job.config["HostConfig"]["RestartPolicy"]["Name"] == "no")
        #expect(job.config["HostConfig"]["PortBindings"].object.isEmpty)
        #expect(job.config["ExposedPorts"]["9010/tcp"] != .null && job.config["ExposedPorts"]["8080/tcp"] == .null)
        #expect(job.config["NetworkingConfig"]["EndpointsConfig"]["jobs_default"]["Aliases"].strings == [job.name])
        #expect(job.mounts.contains { $0.name == "jobs_data" && $0.destination == "/data" })
        let source = URL(fileURLWithPath: directory).resolvingSymlinksInPath().path
        #expect(job.mounts.contains { $0.source == source && $0.destination == "/workspace" && !$0.rw })
        let start = await gateway.handle(try Request(method: "POST", uri: "/containers/\(id)/start"))
        try #require(start.status == 204)
        try await engine.run(.up(wait: true))
        let regular = try store.container("jobs-server")
        #expect(regular.id != id && regular.config["Cmd"] == ["original", "--flag"])
        try await engine.run(.stop(services: ["api"]))
        #expect(try await engine.request("/containers/\(id)/json")["State"]["Running"] == true)
        try await engine.run(.restart(services: ["api"]))
        #expect(try await engine.runningContainerID(for: "api") == regular.id)
        try await engine.run(.downWithVolumes)
        #expect(Set(store.snapshot().containers.keys) == [id])
        #expect(store.snapshot().volumes["jobs_data"] != nil)
        #expect(store.snapshot().networks.values.contains { $0["Name"] == "jobs_default" })
        _ = await gateway.handle(try Request(method: "DELETE", uri: "/containers/\(id)?force=1"))
        try await engine.run(.downWithVolumes)
        #expect(store.snapshot().volumes.isEmpty && store.snapshot().networks.isEmpty)
    }
}

@Test func composeRunNoDepsPreservesDefaultsAndScopesNamesPortsAndAliases() async throws {
    try await withReplicaFixture { store, _, _, socket in
        let directory = URL(fileURLWithPath: socket).deletingLastPathComponent().path
        let engine = try ComposeOrchestrator(project: runProject(directory), socket: socket)
        var options = ComposeRunOptions()
        options.name = "jobs-server"
        await #expect(throws: APIError.self) { try await engine.prepareOneOff(service: "api", options: options) }
        #expect(store.snapshot().containers.isEmpty && store.snapshot().networks.isEmpty)
        options.noDeps = true
        options.name = "manual-check"
        options.useAliases = true
        options.servicePorts = true
        options.autoRemove = true
        options.tty = true
        let id = try await engine.prepareOneOff(service: "api", options: options)
        let job = try store.container("manual-check")
        #expect(job.id == id && store.snapshot().containers.count == 1)
        #expect(job.config["Cmd"] == ["original", "--flag"] && job.config["Entrypoint"] == ["runner"])
        #expect(job.config["User"] == "42" && job.config["WorkingDir"] == "/workspace")
        #expect(job.config["Tty"] == true && job.config["OpenStdin"] == true)
        #expect(job.config["AttachStdin"] == true && job.config["StdinOnce"] == true)
        #expect(job.config["AttachStdout"] == true && job.config["AttachStderr"] == true)
        #expect(job.config["HostConfig"]["AutoRemove"] == true)
        #expect(!job.config["HostConfig"]["PortBindings"]["8080/tcp"].array.isEmpty)
        #expect(
            job.config["NetworkingConfig"]["EndpointsConfig"]["jobs_default"]["Aliases"] == [
                "manual-check", "api", "backend",
            ])
        await #expect(throws: APIError.self) { try await engine.prepareOneOff(service: "api", options: options) }
        #expect(store.snapshot().containers.count == 1)
    }
}

@Test func composeRunQueuesConcurrentPreparationsAndChecksDependencyHealthBeforeCreatingTheJob() async throws {
    try await withReplicaFixture { store, _, _, socket in
        var model: JSON = [
            "name": "concurrent",
            "services": [
                "job": ["image": "alpine", "network_mode": "none", "pull_policy": "never", "scale": 0],
                "db": ["image": "alpine", "network_mode": "none", "pull_policy": "never"],
            ],
        ]
        let engine = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        async let first = engine.prepareOneOff(service: "job", options: .init())
        async let second = engine.prepareOneOff(service: "job", options: .init())
        let (a, b) = try await (first, second)
        #expect(a != b)
        #expect(try store.container(a).name != store.container(b).name)
        #expect(store.snapshot().containers.count == 2)
        model["services"]["job"]["depends_on"] = ["db": ["condition": "service_healthy"]]
        let health = try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        do {
            _ = try await health.prepareOneOff(service: "job", options: .init())
            Issue.record("ran before required dependency was healthy")
        } catch let error as APIError { #expect(error.message.contains("no healthcheck")) }
        #expect(store.snapshot().containers.count == 3)
        #expect(try await health.runningContainerID(for: "db") == store.container("concurrent-db-1").id)
    }
}
