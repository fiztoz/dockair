import Foundation
import Testing

@testable import DockAirCore

private var examplePod: JSON {
    [
        "name": "namespace", "networks": ["default": ["name": "namespace_default", "ipam": [:]]],
        "volumes": ["db-data": ["name": "namespace_db-data"]],
        "services": [
            "db": [
                "image": "postgres:17-alpine", "restart": "unless-stopped", "networks": ["default": nil],
                "volumes": [["type": "volume", "source": "db-data", "target": "/data", "volume": ["nocopy": true]]],
            ],
            "app": [
                "image": "example/app:local", "command": ["sleep", "infinity"], "network_mode": "service:db",
                "environment": ["PRESENT": "$$literal", "MISSING": nil],
                "user": "1000:1000", "working_dir": "/work",
                "depends_on": ["db": ["condition": "service_started", "required": true, "restart": true]],
            ],
        ],
    ]
}

@Test func composePodBindConsistencyMatchesStock() throws {
    for hint in ["", "cached", "delegated", "consistent", "default", "unknown"] {
        var project = examplePod
        project["services"]["app"]["volumes"] = [
            [
                "type": "bind", "source": "/private/tmp", "target": "/workspace", "consistency": .string(hint),
                "read_only": true,
            ]
        ]
        if ["", "cached", "delegated"].contains(hint) {
            let plan = try ComposePodPlan(config: project.data(), cpus: 1, memoryMiB: 512)
            let member = try #require(plan.configuration["members"].array.first { $0["name"] == "app" })
            #expect(member["mounts"].array[0]["readOnly"] == true)
        } else {
            do {
                _ = try ComposePodPlan(config: project.data(), cpus: 1, memoryMiB: 512)
                Issue.record("accepted \(hint)")
            } catch let error as APIError {
                #expect(error.status == 501)
                if hint != "unknown" { #expect(error.message.contains("immediate host/guest consistency")) }
            }
        }
    }
}

@Test func composePodPlanKeepsServiceBoundariesAndRealImageDefaults() throws {
    var project = examplePod
    project["services"]["app"]["entrypoint"] = []
    project["services"]["app"]["labels"] = ["devcontainer.local_folder": "/example"]
    let plan = try ComposePodPlan(config: project.data(), cpus: 1, memoryMiB: 512)
    let members = plan.configuration["members"].array
    #expect(members.map { $0["name"].string } == ["db", "app"])
    #expect(members[0]["image"] == "postgres:17-alpine" && members[0]["restart"] == "unless-stopped")
    #expect(members[0]["entrypoint"] == .null && members[0]["command"] == .null)
    #expect(
        members[0]["mounts"].array == [
            [
                "type": "volume", "source": "namespace_db-data", "destination": "/data", "readOnly": false,
                "noCopy": true,
            ]
        ])
    #expect(members[1]["entrypoint"] == [] && members[1]["command"] == ["sleep", "infinity"])
    #expect(members[1]["environment"] == ["PRESENT": "$literal", "MISSING": nil])
    #expect(members[1]["user"] == "1000:1000" && members[1]["workingDir"] == "/work")
    #expect(members[1]["restart"] == "no")
    #expect(members[1]["labels"] == ["devcontainer.local_folder": "/example"])
}

@Test func composePodRejectsUnrepresentableTopologiesMountsAndServiceOptions() throws {
    func rejected(_ project: JSON, _ message: String, cpus: Int = 1, memory: Int = 512) {
        do {
            _ = try ComposePodPlan(config: project.data(), cpus: cpus, memoryMiB: memory)
            Issue.record("unexpectedly accepted pod configuration for \(message)")
        } catch {
            #expect(String(describing: error).contains(message))
        }
    }
    let project = examplePod
    var modified = project
    modified["services"]["app"]["ports"] = [["target": 5432]]
    rejected(modified, "pod service app option ports")
    modified = project
    modified["services"]["db"]["network_mode"] = "service:app"
    rejected(modified, "exactly one")
    modified = project
    modified["services"]["app"]["depends_on"]["db"]["condition"] = "service_healthy"
    rejected(modified, "service_started")
    modified = project
    modified["services"]["app"]["volumes"] = project["services"]["db"]["volumes"]
    rejected(modified, "one mount")
    modified = project
    modified["services"]["app"]["volumes"] = [
        ["type": "bind", "source": "/this-dockair-pod-path-does-not-exist", "target": "/src"]
    ]
    rejected(modified, "existing host directory")
    modified = project
    modified["volumes"]["db-data"]["external"] = true
    rejected(modified, "project-owned")
    modified = project
    modified["networks"]["default"]["name"] = "existing-bridge"
    rejected(modified, "implicit project network")
    modified = project
    modified["services"]["app"]["restart"] = "always"
    rejected(modified, "restart policies")
    rejected(project, "CPU count", cpus: 0)
    rejected(project, "256 MiB", memory: 128)
    #expect(throws: APIError.self) { try ComposePodPlan.validateProjectName("../foreign") }
}

@Test(.enabled(if: (try? executablePath("docker")) != nil && (try? executablePath("docker-compose")) != nil))
func composePodCLIUsesCanonicalActiveServicesAndExecutesPrivateHelper() async throws {
    let directory = URL(fileURLWithPath: try temporaryDirectory())
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let flag = directory.appendingPathComponent("calls")
    let helper = directory.appendingPathComponent("host.py")
    let yaml = directory.appendingPathComponent("compose.yaml")
    let fixture = """
        name: ${POD_TEST_PROJECT:?set POD_TEST_PROJECT}
        services:
          app:
            profiles: [dev]
            build: .
            network_mode: service:db
            command: [sleep, infinity]
            volumes: [".:/workspace:ro,cached"]
          db:
            image: postgres:17-alpine
            restart: unless-stopped
            environment:
              POSTGRES_PASSWORD: ${POD_TEST_DB_PASSWORD:?set POD_TEST_DB_PASSWORD}
            volumes: [data:/var/lib/postgresql]
          unused:
            profiles: [unrelated]
            image: alpine
            network_mode: none
        volumes:
          data: {}
        """
    try Data(fixture.utf8).write(to: yaml)
    let devFolder = directory.appendingPathComponent(".devcontainer", isDirectory: true)
    try FileManager.default.createDirectory(at: devFolder, withIntermediateDirectories: false)
    let devConfig = devFolder.appendingPathComponent("devcontainer.json")
    let devDeclaration = """
        { // Dev Containers accepts comments and a trailing comma.
            "service":"app", "dockerComposeFile":["../compose.yaml"],
        }
        """
    try Data(devDeclaration.utf8).write(to: devConfig)
    try Data(
        """
        import json, os, sys
        with open(os.environ['PROBE_CALLS'], 'a') as seen:
            seen.write(sys.argv[1] + '\\n')
        result = {'args': sys.argv[1:], 'cli': os.environ['DOCKAIR_POD_DOCKAIR']}
        if sys.argv[1] == 'up': result['pod'] = json.load(sys.stdin)
        print(json.dumps(result))
        if sys.argv[1] == 'exec':
            print('guest diagnostic', file=sys.stderr)
            sys.exit(37)
        """.utf8
    ).write(to: helper)
    var environment = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("COMPOSE_") && !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("DOCKAIR_")
    }
    environment["POD_TEST_PROJECT"] = "byenvironment"
    environment["POD_TEST_DB_PASSWORD"] = "synthetic from the parent"
    environment["PROBE_CALLS"] = flag.path
    environment["DOCKAIR_POD_HOST"] = helper.path
    let executable = repository.appendingPathComponent(".build/debug/dockair")
    let cli = ProcessRunner(binary: executable.path, environment: environment)
    let stock = ["compose", "-p", "activepod", "--data-dir", directory.path, "-f", yaml.path]
    let inactive = try await cli.run(stock + ["pod", "up"])
    #expect(inactive.code != 0 && String(decoding: inactive.stderr, as: UTF8.self).contains("two active services"))
    let conflicting = try await cli.run(stock + ["pod", "up", "--project-networking", "--live-replacement"])
    #expect(conflicting.code != 0 && String(decoding: conflicting.stderr, as: UTF8.self).contains("cannot be combined"))
    #expect(!FileManager.default.fileExists(atPath: flag.path))
    // Pass YAML on stdin through normal Compose. A second private stream carries the normalized plan to the host.
    let stream = try FileHandle(forReadingFrom: yaml)
    defer { try? stream.close() }
    let up = try JSON.decode(
        await cli.checked(
            [
                "compose", "-p", "activepod", "pod", "--data-dir", directory.path, "up", "-f", "-", "--profile", "dev",
                "--project-directory", directory.path, "--cpus", "1", "--memory-mib", "384", "--supervisor",
                "/example/signed",
            ],
            stdin: stream))
    let members = up["pod"]["members"].array
    let state = directory.standardizedFileURL.appendingPathComponent("pods/activepod").path
    #expect(up["args"].strings == ["up", "--state-dir", state, "--supervisor", "/example/signed"])
    #expect(up["cli"].string == executable.resolvingSymlinksInPath().path)
    #expect(up["pod"]["id"] == "activepod" && up["pod"]["memoryMiB"].int == 384)
    #expect(members.map { $0["name"].string } == ["db", "app"])
    #expect(members[0]["environment"] == ["POSTGRES_PASSWORD": "synthetic from the parent"])
    #expect(members.allSatisfy { $0["configHash"].string.count == 64 })
    #expect(members[1]["workspaceLabels"]["devcontainer.local_folder"] == .null)
    func workspaceMembers() async throws -> [JSON] {
        try JSON.decode(await cli.checked(stock + ["--profile", "dev", "pod", "up"]))["pod"]["members"].array
    }
    let labeled = try await workspaceMembers()
    #expect(labeled[0]["workspaceLabels"]["devcontainer.local_folder"] == .null)
    #expect(labeled[1]["workspaceLabels"]["devcontainer.local_folder"] == .string(directory.path))
    #expect(labeled[1]["workspaceLabels"]["devcontainer.config_file"] == .string(devConfig.path))
    #expect(labeled[1]["configHash"] == members[1]["configHash"])
    let networked = try JSON.decode(
        await cli.checked(stock + ["--profile", "dev", "pod", "up", "--project-networking"]))
    let networkedMembers = networked["pod"]["members"].array
    #expect(networked["pod"]["projectNetworks"] == ["activepod_default"])
    #expect(networkedMembers.map { $0["namespaceOwner"].string } == ["db", "db"])
    #expect(networkedMembers[1]["workspaceLabels"] == labeled[1]["workspaceLabels"])
    #expect(networkedMembers.map { $0["configHash"] } == members.map { $0["configHash"] })
    #expect(networkedMembers[0]["mounts"] == members[0]["mounts"])
    let discovered = try JSON.decode(
        await cli.checked([
            "compose", "-p", "activepod", "--project-directory", directory.path, "--profile", "dev", "pod", "up",
        ]))
    #expect(discovered["pod"]["members"].array[1]["workspaceLabels"] == labeled[1]["workspaceLabels"])
    try Data(devDeclaration.replacingOccurrences(of: "../compose.yaml", with: "../unrelated.yaml").utf8).write(
        to: devConfig)
    #expect(try await workspaceMembers()[1]["workspaceLabels"]["devcontainer.local_folder"] == .null)
    #expect(members[0]["mounts"].array.first?["source"] == "activepod_data")
    #expect(members[1]["image"] == "activepod-app")
    let bind = try #require(members[1]["mounts"].array.first)
    #expect(bind["type"] == "bind" && bind["readOnly"] == true && bind["destination"] == "/workspace")
    #expect(
        URL(fileURLWithPath: bind["source"].string).resolvingSymlinksInPath() == directory.resolvingSymlinksInPath())
    let inferred = try JSON.decode(
        await cli.checked(["compose", "-f", yaml.path, "--data-dir", directory.path, "pod", "status"]))
    #expect(
        inferred["args"].strings == [
            "status", "--state-dir", directory.standardizedFileURL.appendingPathComponent("pods/byenvironment").path,
        ])
    try FileManager.default.removeItem(at: yaml)
    #expect(
        try JSON.decode(await cli.checked(stock + ["pod", "port", "web", "80"]))["args"].strings == [
            "port", "--state-dir", state, "--service", "web", "--target", "80",
        ])
    let invalidPort = try await cli.run(stock + ["pod", "port", "web", "65536"])
    #expect(invalidPort.code != 0 && String(decoding: invalidPort.stderr, as: UTF8.self).contains("1–65535"))
    let exec = try await cli.run(stock + ["pod", "exec", "app", "printf", "%s", "-p", "two words", ""])
    #expect(exec.code == 37 && String(decoding: exec.stderr, as: UTF8.self).contains("guest diagnostic"))
    #expect(
        try JSON.decode(exec.stdout)["args"].strings == [
            "exec", "--state-dir", state, "--service", "app", "--", "printf", "%s", "-p", "two words", "",
        ])
    #expect(
        try JSON.decode(await cli.checked(stock + ["pod", "status"]))["args"].strings == [
            "status", "--state-dir", state,
        ])
    #expect(
        try JSON.decode(await cli.checked(stock + ["pod", "logs", "db"]))["args"].strings == [
            "logs", "--state-dir", state, "--service", "db",
        ])
    #expect(
        try JSON.decode(await cli.checked(stock + ["pod", "down", "--volumes"]))["args"].strings == [
            "down", "--state-dir", state, "--volumes",
        ])
}
