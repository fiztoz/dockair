import Foundation
import Testing

@testable import DockAirCore

private let labelProject: JSON = [
    "name": "labels",
    "services": [
        "app": [
            "image": "alpine", "network_mode": "none", "labels": ["example.owner": "app", "empty": ""],
            "volumes": [["type": "volume", "source": "data", "target": "/data"]],
        ]
    ],
    "networks": ["lane": ["name": "labels-lane", "labels": ["example.owner": "network"]]],
    "volumes": [
        "data": ["name": "labels-data", "driver_opts": ["type": "directory"], "labels": ["example.owner": "volume"]]
    ],
]

@Test func composeLabelsRejectInvalidMapsAndReservedOwnershipBeforeCreatingResources() throws {
    for (section, key) in [("services", "app"), ("networks", "lane"), ("volumes", "data")] {
        for invalid: JSON in [
            ["com.dockair.compose.project": "other"], ["com.dockair.compose.volume-instance": "other"],
            ["io.dockair.id": "fake"], ["com.docker.compose.project": "other"], ["": "empty-key"],
            ["key": "a\0b"], ["key": 123], ["list-is-not-normalized"],
        ] {
            var model = labelProject
            model[section][key]["labels"] = invalid
            #expect(throws: APIError.self) { try ComposeProject(config: model.data()) }
        }
    }
    var anonymous = labelProject
    anonymous["volumes"]["data"]["labels"] = [anonymousVolumeLabel: ""]
    #expect(throws: APIError.self) { try ComposeProject(config: anonymous.data()) }
    for (section, key) in [("networks", "lane"), ("volumes", "data")] {
        var external = labelProject
        external[section][key] = ["name": "existing", "external": true, "labels": [:]]
        #expect(throws: APIError.self) { try ComposeProject(config: external.data()) }
    }
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeLabelsParseTheCheckedInRebuildProjectWithDockerCompose() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let runner = ProcessRunner(
        binary: try executablePath("docker-compose"),
        environment: [
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "", "DOCKER_CONFIG": "/var/empty",
            "DOCKER_HOST": "unix:///dev/null/disabled.sock", "REBUILD_OWNER": "offline-rebuild-owner",
            "REBUILD_IMAGE": "local/rebuild:dev",
        ])
    let file = root.appendingPathComponent("examples/compose-rebuild/compose.yaml")
    let model = try await runner.checked(["-p", "labels", "-f", file.path, "config", "--format", "json"])
    let project = try ComposeProject(config: model)
    let userLabels = ["com.dockair.tests.compose-rebuild.owner": "offline-rebuild-owner"]
    #expect(project.services.count == 3 && project.services.allSatisfy { $0.config["Labels"] == .strings(userLabels) })
    #expect(project.networkLabels == ["default": userLabels])
    #expect(project.volumeLabels == ["db-data": userLabels, "cache-data": userLabels])

    let input = Pipe()
    defer { try? input.fileHandleForReading.close() }
    try input.fileHandleForWriting.write(
        contentsOf: Data(
            """
            services:
              app:
                image: alpine
                labels: [flag, empty=, value=a=b]
                volumes: [data:/data]
            networks:
              default:
                labels: {number: 7, toggle: true}
            volumes:
              data:
                labels: {blank: null}
            """.utf8))
    try input.fileHandleForWriting.close()
    let normalized = try await runner.checked(
        ["-p", "labels", "-f", "-", "config", "--format", "json"], stdin: input.fileHandleForReading)
    let parsed = try ComposeProject(config: normalized)
    #expect(parsed.services.first?.config["Labels"] == ["flag": "", "empty": "", "value": "a=b"])
    #expect(parsed.networkLabels["default"] == ["number": "7", "toggle": "true"])
    #expect(parsed.volumeLabels["data"] == ["blank": ""])
}

@Test func composeLabelsAreInspectedAndUpdatedWithoutReplacingSharedResources() async throws {
    try await withComposeRecreationFixture { _, store, _, _, socket in
        func engine(_ model: JSON) throws -> ComposeOrchestrator {
            try ComposeOrchestrator(project: ComposeProject(config: model.data()), socket: socket)
        }
        func inspect(_ path: String) async throws -> JSON {
            let response = try await requestDaemon(socket: socket, path: path)
            try #require(response.status == 200)
            return try JSON.decode(response.body)
        }
        let original = try engine(labelProject)
        try await original.run(.up(wait: false))
        let app = try await inspect("/containers/labels-app-1/json")
        let network = try await inspect("/networks/labels-lane")
        let volume = try await inspect("/volumes/labels-data")
        try #require(volume["Mountpoint"].string == store.directory + "/volumes/labels-data/_data")
        let marker = URL(fileURLWithPath: volume["Mountpoint"].string).appendingPathComponent("retained.txt")
        try Data("developer data".utf8).write(to: marker)
        #expect(app["Config"]["Labels"]["example.owner"] == "app")
        #expect(app["Config"]["Labels"]["empty"] == "")
        #expect(app["Config"]["Labels"]["com.dockair.compose.project"] == "labels")
        #expect(
            network["Labels"]["example.owner"] == "network"
                && network["Labels"]["com.dockair.compose.network"] == "lane")
        #expect(
            volume["Labels"]["example.owner"] == "volume" && volume["Labels"]["com.dockair.compose.volume"] == "data")
        #expect(volume["Labels"][composeVolumeInstanceLabel].string.count == 64)
        try await original.run(.up(wait: false))
        #expect(try store.container("labels-app-1").id == app["Id"].string)
        var edited = labelProject
        edited["services"]["app"]["labels"]["example.owner"] = "changed"
        for (section, key, name) in [
            ("networks", "lane", "network labels-lane"), ("volumes", "data", "volume labels-data"),
        ] {
            var drift = edited
            drift[section][key]["labels"] = [:]
            try await expectComposeFailure(409, containing: name + " labels have changed") {
                try await engine(drift).run(.up(wait: false))
            }
            #expect(try store.container("labels-app-1").id == app["Id"].string)
        }
        try await engine(edited).run(.up(wait: false))
        let changed = try await inspect("/containers/labels-app-1/json")
        #expect(changed["Id"] != app["Id"] && changed["Config"]["Labels"]["example.owner"] == "changed")
        #expect(try await inspect("/networks/labels-lane")["Id"] == network["Id"])
        #expect(try await inspect("/volumes/labels-data") == volume)
        #expect(try String(contentsOf: marker, encoding: .utf8) == "developer data")
        try await engine(edited).run(.downWithVolumes)
        #expect(
            store.snapshot().containers.isEmpty && store.snapshot().networks.isEmpty && store.snapshot().volumes.isEmpty
        )
    }
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeLabelFilesUseOrderedResolvedLabelsAndRecreateOnSourceChanges() async throws {
    try await withComposeRecreationFixture { directory, store, _, _, socket in
        let work = URL(fileURLWithPath: directory)
        let base = work.appendingPathComponent("base.labels")
        let last = work.appendingPathComponent("last.labels")
        let alternate = work.appendingPathComponent("alternate.labels")
        let file = work.appendingPathComponent("compose.yaml")
        let lastText = "shared=later\ninline=file\nempty=\n"
        try Data("shared=base\nonlyBase=kept\ninline=base\n".utf8).write(to: base)
        try Data(lastText.utf8).write(to: last)
        try Data(lastText.utf8).write(to: alternate)
        let runner = ProcessRunner(
            binary: "docker-compose", environment: ["DOCKER_HOST": "unix:///dev/null/disabled.sock"])
        func normalize(_ second: String) async throws -> Data {
            let source = """
                services:
                  app:
                    image: alpine
                    network_mode: none
                    label_file: [base.labels, \(second)]
                    labels: {inline: service}
                """
            try Data(source.utf8).write(to: file)
            return try await runner.checked(["-p", "labels", "-f", file.path, "config", "--format", "json"])
        }
        func up(_ snapshot: Data) async throws -> ContainerRecord {
            let engine = try ComposeOrchestrator(project: ComposeProject(config: snapshot), socket: socket)
            try await engine.run(.up(wait: false))
            return try store.container("labels-app-1")
        }

        let snapshot = try await normalize(last.lastPathComponent)
        try FileManager.default.removeItem(at: last)
        let expected: JSON = ["shared": "later", "onlyBase": "kept", "inline": "service", "empty": ""]
        let stock = try ComposeProject(config: snapshot)
        let pod = try ComposeProject(config: snapshot, enginePodProject: "labels")
        #expect(stock.services[0].config["Labels"] == expected)
        #expect(pod.services[0].config["Labels"] == expected)
        let original = try await up(snapshot)
        try Data((lastText + "# comment only\n").utf8).write(to: last)
        #expect(try await up(normalize(last.lastPathComponent)).id == original.id)

        let moved = try await up(normalize(alternate.lastPathComponent))
        #expect(moved.id != original.id)
        #expect(moved.config["Labels"]["shared"] == "later")
        try Data("shared=edited\n".utf8).write(to: alternate)
        let changed = try await up(normalize(alternate.lastPathComponent))
        #expect(changed.id != moved.id)
        #expect(changed.config["Labels"]["shared"] == "edited")
        #expect(changed.config["Labels"]["inline"] == "service" && changed.config["Labels"]["empty"] == .null)

        try Data("io.dockair.id=other\n".utf8).write(to: alternate)
        let reserved = try await normalize(alternate.lastPathComponent)
        for backend in [nil, "labels"] as [String?] {
            #expect(throws: APIError.self) { try ComposeProject(config: reserved, enginePodProject: backend) }
        }
        try FileManager.default.removeItem(at: alternate)
        await #expect(throws: CommandError.self) { try await normalize(alternate.lastPathComponent) }
        #expect(try store.container("labels-app-1").id == changed.id)
    }
}
