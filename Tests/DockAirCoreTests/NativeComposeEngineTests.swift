import Foundation
import Testing

@testable import DockAirCore

private let nativeComposeEngineEnabled =
    ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
    && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_ENGINE"] == "1"

@Test(.enabled(if: nativeComposeEngineEnabled))
func nativeDockAirComposeDNSLifecycle() async throws {
    try await runNativeComposeExample("compose-dns")
}

@Test(.enabled(if: nativeComposeEngineEnabled))
func nativeDockAirComposeMultiNetworkLifecycle() async throws {
    try await runNativeComposeExample("compose-multinet")
}

@Test(.enabled(if: nativeComposeEngineEnabled))
func nativeDockAirComposeNamedVolumeLifecycle() async throws {
    try await runNativeComposeExample("compose-dockair")
}

@Test(.enabled(if: nativeComposeEngineEnabled))
func nativeDockAirComposeBindMounts() async throws {
    try await runNativeComposeExample("compose-bind")
}

@Test(.enabled(if: nativeComposeEngineEnabled))
func nativeDockAirComposeStopsAndResumesSelectedServices() async throws {
    let runtime = try await NativeRuntime()
    _ = try await runtime.image("alpine:3.22")
    let before = try await capturePhase2Profile(runtime)
    let directory = try temporaryDirectory()
    let project = "stop-" + String(newID().prefix(12))
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let client = directory + "/client"
    try privateDirectory(client + "/cli-plugins")
    try FileManager.default.createSymbolicLink(
        atPath: client + "/cli-plugins/docker-compose", withDestinationPath: try executablePath("docker-compose"))
    var env = ProcessInfo.processInfo.environment.filter {
        !["DOCKER_", "DOCKAIR_", "COMPOSE_"].contains(where: $0.key.hasPrefix)
    }
    env["DOCKER_CONFIG"] = client
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: env)
    let cli = ProcessRunner(binary: binary, environment: env)
    let overlay = URL(fileURLWithPath: directory + "/profile.yaml")
    let profile = """
        services:
          worker:
            init: true
          reader:
            profiles: [tools]
            init: false
            stop_signal: SIGUSR1
            stop_grace_period: 3.75s
            command:
              - sh
              - -c
              - |
                trap 'sleep 0.2; echo flushed >>/root/shutdown; exit 0' USR1
                echo ready >/root/ready
                while :; do sleep 0.1; done
        """
    try Data(profile.utf8).write(to: overlay)
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let server = try await GatewayServer.start(gateway: gateway, socket: directory + "/docker.sock")
    let compose = [
        "compose", "--socket", server.socket, "-p", project, "-f",
        root.appendingPathComponent("examples/compose-dockair/compose.yaml").path, "-f", overlay.path,
    ]
    let worker = project + "-worker-1"
    let reader = project + "-reader-1"
    func run(_ args: [String]) async throws {
        _ = try await cli.checked(compose + args, timeout: .seconds(120))
    }
    func exec(_ name: String, _ args: [String]) async throws -> Data {
        try await docker.checked(["--host", "unix://" + server.socket, "exec", name] + args)
    }
    let all = ["--profile", "tools"]
    do {
        try await run(["up", "-d", "--wait", "reader"])
        let first = store.snapshot()
        let dependency = try store.container(worker)
        let selected = try store.container(reader)
        let inspected = try JSON.decode(
            try await docker.checked(["--host", "unix://" + server.socket, "inspect", reader, worker]))
        let config = try #require(inspected.array.first?["Config"])
        try #require(config["StopSignal"] == "SIGUSR1" && config["StopTimeout"] == 3)
        try #require(inspected.array.first?["HostConfig"]["Init"] == false)
        try #require(inspected.array.last?["HostConfig"]["Init"] == true)
        try await eventually { (try? await exec(reader, ["cat", "/root/ready"])) == Data("ready\n".utf8) }
        let direct = try await exec(reader, ["cat", "/proc/1/cmdline"])
        let wrapped = try await exec(worker, ["cat", "/proc/1/cmdline"])
        try #require(direct.starts(with: Data("sh\0-c\0".utf8)))
        try #require(wrapped.starts(with: Data("/.cz-init\0--\0sh\0-c\0".utf8)))
        // The worker wrote its readiness marker and exec'd sleep. Read the actual workload's
        // parent and argv to prove that the stock init launched it as a child.
        let child = #"""
            pid=$(pidof sleep)
            grep -Eq '^PPid:[[:space:]]+1$' "/proc/$pid/status"
            cat "/proc/$pid/cmdline"
            """#
        try await eventually {
            (try? await exec(worker, ["sh", "-ec", child])) == Data(["sleep", "300", ""].joined(separator: "\0").utf8)
        }
        let boot = try await exec(worker, ["cat", "/proc/sys/kernel/random/boot_id"])
        _ = try await exec(worker, ["sh", "-ec", #"printf %s "$1" >/data/marker"#, "--", project])
        _ = try await exec(reader, ["sh", "-ec", #"printf %s "$1" >/root/marker"#, "--", project])
        for _ in 0..<2 { try await run(["stop", "reader"]) }
        let stopped = try await runtime.container(selected.runtimeName)
        try #require(stopped["status"]["state"].string == "stopped")
        try #require(try await exec(worker, ["cat", "/proc/sys/kernel/random/boot_id"]) == boot)
        // Up would have to resolve this new image; start must resume the original guest in place.
        let edited = """
            services:
              reader:
                profiles: [tools]
                image: localhost/\(project):unbuilt
                pull_policy: never
                command: ["false"]
            """
        try Data(edited.utf8).write(to: overlay, options: .atomic)
        for _ in 0..<2 { try await run(["start", "--wait", "reader"]) }
        try #require(try store.container(reader).id == selected.id)
        try #require(try await exec(reader, ["cat", "/root/shutdown"]) == Data("flushed\n".utf8))
        try #require(try await exec(reader, ["cat", "/root/marker"]) == Data(project.utf8))
        try #require(try await exec(reader, ["cat", "/data/marker"]) == Data(project.utf8))
        try #require(try await exec(worker, ["cat", "/proc/sys/kernel/random/boot_id"]) == boot)
        try await run(all + ["stop"])
        for record in [dependency, selected] {
            let stopped = try await runtime.container(record.runtimeName)
            try #require(stopped["status"]["state"].string == "stopped")
            try #require(try store.container(record.name).id == record.id)
        }
        try await run(["start", "--wait", "reader"])
        try #require(try await exec(worker, ["cat", "/proc/sys/kernel/random/boot_id"]) != boot)
        try #require(try await exec(reader, ["cat", "/root/marker"]) == Data(project.utf8))
        try #require(try await exec(reader, ["cat", "/data/marker"]) == Data(project.utf8))
        for record in [dependency, selected] { try #require(try store.container(record.name).id == record.id) }
        try #require(store.snapshot().volumes == first.volumes)
        try await run(all + ["down", "--volumes"])
    } catch {
        do { try await run(all + ["down", "--volumes"]) } catch {
            Issue.record("Compose stop cleanup failed: \(error)")
        }
        await server.stop()
        if try await capturePhase2Profile(runtime) == before { try FileManager.default.removeItem(atPath: directory) }
        throw error
    }
    await server.stop()
    try #require(try await capturePhase2Profile(runtime) == before, "retained fixture \(directory)")
    try FileManager.default.removeItem(atPath: directory)
}

private func runNativeComposeExample(_ example: String) async throws {
    let runtime = try await NativeRuntime()
    for image in ["alpine:3.22", "python:3.12-alpine", serviceDNSImage] {
        _ = try await runtime.image(image)
    }
    let baseline = try await capturePhase2Profile(runtime)
    let directory = try temporaryDirectory()
    let store = try Store(directory: directory + "/state")
    let gateway = Gateway(store: store, runtime: runtime)
    let socket = directory + "/docker.sock"
    let server = try await GatewayServer.start(gateway: gateway, socket: socket)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let project = "dockair-engine-" + String(newID().prefix(10))
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"]
        ?? root.appendingPathComponent(".build/debug/dockair").path
    let dockair = ProcessRunner(binary: binary)
    let composeFile =
        example == "compose-bind"
        ? URL(fileURLWithPath: directory + "/compose.yaml")
        : root.appendingPathComponent("examples/" + example + "/compose.yaml")
    var compose = [
        "compose", "--socket", socket, "-p", project, "-f",
        composeFile.path,
    ]
    if example == "compose-multinet" {
        let overlay = URL(fileURLWithPath: directory + "/egress.yaml")
        try Data("services:\n  client:\n    networks:\n      front:\n        gw_priority: 10\n".utf8)
            .write(to: overlay)
        compose += ["-f", overlay.path]
    }
    let docker = ProcessRunner(binary: try executablePath("docker"))
    @discardableResult
    func exec(_ name: String, _ arguments: [String]) async throws -> String {
        let result = try await docker.checked(
            ["--host", "unix://" + socket, "exec", project + "-" + name + "-1"] + arguments)
        return String(decoding: result, as: UTF8.self)
    }

    do {
        if example == "compose-bind" {
            let yaml = """
                services:
                  app:
                    image: alpine:3.22
                    network_mode: none
                    command: [sleep, "600"]
                    volumes:
                      - ./output:/out
                      - type: bind
                        source: ./input file
                        target: /input
                        read_only: true
                        bind:
                          create_host_path: false
                      - data:/data
                volumes:
                  data: {}
                """
            try Data(yaml.utf8).write(to: composeFile)
            let missing = try await dockair.run(compose + ["up", "-d"], timeout: .seconds(90))
            try #require(missing.code != 0)
            #expect(String(decoding: missing.stderr, as: UTF8.self).contains("bind source path does not exist"))
            #expect(!FileManager.default.fileExists(atPath: directory + "/input file"))
            #expect(!FileManager.default.fileExists(atPath: directory + "/output"))
            try Data("bound file".utf8).write(to: URL(fileURLWithPath: directory + "/input file"))
        }
        _ = try await dockair.checked(compose + ["up", "-d", "--wait"], timeout: .seconds(180))
        let first = store.snapshot()
        switch example {
        case "compose-multinet":
            try #require(first.containers.count == 3 && first.networks.count == 2)
            let id = try store.container(project + "-client-1").id
            let inspected = try await docker.checked(["--host", "unix://" + socket, "inspect", id])
            let details = try #require(try JSON.decode(inspected).array.first)
            let gateways = details["NetworkSettings"]["Networks"]
            let front = gateways[project + "_front"]["Gateway"].string
            let back = gateways[project + "_back"]["Gateway"].string
            try #require(!front.isEmpty && !back.isEmpty && front != back)
            let route = try await exec("client", ["ip", "-4", "route", "show", "default"])
            try #require(route.split(separator: "\n").count == 1 && route.hasPrefix("default via " + front + " "))
            let wget = compose + ["exec", "-T", "client", "wget", "-qO-"]
            for alias in ["frontend", "backend"] {
                let body = try await dockair.checked(wget + ["http://\(alias).internal:8080/"])
                #expect(body == Data("\(alias)-ready\n".utf8))
            }
        case "compose-dockair":
            try #require(first.containers.count == 2 && first.networks.isEmpty && first.volumes.count == 1)
            #expect(try await exec("reader", ["cat", "/data/ready"]) == "shared-ready\n")
            try await exec("worker", ["sh", "-c", "echo persist > /data/marker"])
        case "compose-bind":
            try #require(first.containers.count == 1 && first.networks.isEmpty && first.volumes.count == 1)
            #expect(try await exec("app", ["cat", "/input"]) == "bound file")
            try await exec(
                "app", ["sh", "-ec", "! (echo denied >> /input); cp /input /out/result; cp /input /data/result"])
            #expect(try String(contentsOfFile: directory + "/output/result", encoding: .utf8) == "bound file")
            #expect(try String(contentsOfFile: directory + "/input file", encoding: .utf8) == "bound file")
        default:
            try #require(first.containers.count == 2 && first.networks.count == 1)
            #expect(try await exec("reader", ["wget", "-qO-", "http://api.internal:8080/"]) == "dns-ready\n")
        }
        _ = try await dockair.checked(compose + ["up", "-d", "--wait"], timeout: .seconds(90))
        #expect(Set(store.snapshot().containers.keys) == Set(first.containers.keys))
        for _ in 0..<2 {
            _ = try await dockair.checked(compose + ["down"], timeout: .seconds(90))
            #expect(store.snapshot().containers.isEmpty && store.snapshot().networks.isEmpty)
        }
        if example == "compose-dockair" || example == "compose-bind" {
            try #require(store.snapshot().volumes == first.volumes)
            _ = try await dockair.checked(compose + ["up", "-d", "--wait"], timeout: .seconds(180))
            if example == "compose-bind" {
                #expect(try await exec("app", ["cat", "/data/result"]) == "bound file")
            } else {
                #expect(try await exec("reader", ["cat", "/data/marker"]) == "persist\n")
            }
            _ = try await dockair.checked(compose + ["down", "-v"], timeout: .seconds(90))
            try #require(store.snapshot().volumes.isEmpty)
            if example == "compose-bind" {
                #expect(try String(contentsOfFile: directory + "/output/result", encoding: .utf8) == "bound file")
            }
        }
    } catch {
        // This store and socket are private to the fixture, including on a partial up.
        for record in store.snapshot().containers.values {
            _ = await gateway.handle(try Request(method: "DELETE", uri: "/containers/\(record.id)?force=true"))
        }
        for network in store.snapshot().networks.keys {
            _ = await gateway.handle(try Request(method: "DELETE", uri: "/networks/\(network)"))
        }
        for (name, volume) in store.snapshot().volumes
        where volume["Labels"]["com.dockair.compose.project"].string == project {
            let instance = volume["Labels"][composeVolumeInstanceLabel].string
            _ = await gateway.handle(
                try Request(method: "DELETE", uri: "/volumes/\(name)?dockair-volume-instance=\(name):\(instance)"))
        }
        await server.stop()
        if try await capturePhase2Profile(runtime) == baseline {
            try FileManager.default.removeItem(atPath: directory)
        } else {
            Issue.record("Native inventory changed; retained private fixture at \(directory)")
        }
        throw error
    }
    await server.stop()
    try #require(try await capturePhase2Profile(runtime) == baseline, "retained private fixture at \(directory)")
    try FileManager.default.removeItem(atPath: directory)
}

@Test(.enabled(if: nativeComposeEngineEnabled))
func nativeDockAirComposeProjectLayersAndProfiles() async throws {
    let runtime = try await NativeRuntime()
    let image = "alpine:3.22"
    _ = try await runtime.image(image)
    let baseline = try await capturePhase2Profile(runtime)
    let project = "layers-" + String(newID().prefix(12))
    let directory = try temporaryDirectory()
    let files = URL(fileURLWithPath: directory + "/config")
    let checkout = directory + "/checkout"
    let client = directory + "/client"
    for path in [files.path, checkout, client + "/cli-plugins"] { try privateDirectory(path) }
    try FileManager.default.createSymbolicLink(
        atPath: client + "/cli-plugins/docker-compose", withDestinationPath: try executablePath("docker-compose"))
    let base = """
        services:
          app:
            image: alpine:3.22
            network_mode: none
            pull_policy: never
            command: [sleep, '300']
            volumes: ['./payload:/shared:ro']
            environment: {BUILD_LAYER: base}
          tools:
            image: alpine:3.22
            profiles: [tools]
            depends_on: [app]
            network_mode: none
            pull_policy: never
            command: [sleep, '300']
        """
    let overlay = """
        services:
          app:
            environment: {BUILD_LAYER: '${DOCKAIR_LAYER_TEST:?value required}'}
          metrics:
            image: alpine:3.22
            profiles: [metrics]
            network_mode: none
            pull_policy: never
            command: [sleep, '300']
        """
    try Data(base.utf8).write(to: files.appendingPathComponent("base.yaml"))
    try Data(overlay.utf8).write(to: files.appendingPathComponent("override.yaml"))
    try Data("DOCKAIR_LAYER_TEST=wrong-base\n".utf8).write(to: files.appendingPathComponent("base.env"))
    try Data("DOCKAIR_LAYER_TEST=\(project)\n".utf8).write(to: files.appendingPathComponent("dev.env"))
    try Data(project.utf8).write(to: URL(fileURLWithPath: checkout + "/payload"))

    var env = ProcessInfo.processInfo.environment.filter {
        !["DOCKER_", "COMPOSE_", "DOCKAIR_"].contains(where: $0.key.hasPrefix)
    }
    env["DOCKER_CONFIG"] = client
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let bin =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"]
        ?? repository.appendingPathComponent("bin/dockair").path
    let cli = ProcessRunner(binary: bin, environment: env)
    let store = try Store(directory: directory + "/state")
    let server = try await GatewayServer.start(
        gateway: Gateway(store: store, runtime: runtime), socket: directory + "/docker.sock")
    let flags = [
        "compose", "--socket", server.socket, "-p", project, "--project-directory", checkout,
        "--env-file", files.appendingPathComponent("base.env").path, "--env-file",
        files.appendingPathComponent("dev.env").path,
        "-f", files.appendingPathComponent("base.yaml").path, "-f", "-",
    ]
    func run(_ args: [String]) async throws {
        let input = try FileHandle(forReadingFrom: files.appendingPathComponent("override.yaml"))
        defer { try? input.close() }
        _ = try await cli.checked(flags + args, timeout: .seconds(120), stdin: input)
    }
    let up = ["up", "-d", "--wait"]
    let all = ["--profile", "tools", "--profile", "metrics"]
    do {
        try await run(up)
        let initial = try store.container(project + "-app-1")
        try #require(store.snapshot().containers.count == 1)
        let output = try await ProcessRunner(binary: try executablePath("docker"), environment: env).checked([
            "--host", "unix://" + server.socket, "exec", initial.name, "sh", "-ec",
            #"printf '%s|' "$BUILD_LAYER"; cat /shared"#,
        ])
        try #require(String(decoding: output, as: UTF8.self) == project + "|" + project)
        // The plugin activates a named service's profile without starting the other optional service.
        try await run(up + ["tools"])
        let tools = try store.container(project + "-tools-1")
        try #require(store.snapshot().containers.count == 2 && (try store.container(initial.name)).id == initial.id)
        try await run(["--profile", "tools"] + up)
        try #require(try store.container(tools.name).id == tools.id)
        try await run(all + up)
        try #require(store.snapshot().containers.count == 3 && (try store.container(tools.name)).id == tools.id)
        try #require(try store.container(initial.name).id == initial.id)
        try #require(try store.container(project + "-metrics-1").name == project + "-metrics-1")
        try await run(all + ["down"])
        try #require(store.snapshot().containers.isEmpty)
        try await run(up + ["tools"])
        try #require(Set(store.snapshot().containers.values.map(\.name)) == [initial.name, tools.name])
        try await run(all + ["down"])
        try #require(store.snapshot().containers.isEmpty)
        print(
            "Base and stdin overlay used the second env file and project directory. Both profiles added services; the app kept its ID."
        )
    } catch {
        do { try await run(all + ["down"]) } catch { Issue.record("Compose layers cleanup failed: \(error)") }
        await server.stop()
        if try await capturePhase2Profile(runtime) == baseline { try FileManager.default.removeItem(atPath: directory) }
        throw error
    }
    await server.stop()
    try #require(try await capturePhase2Profile(runtime) == baseline, "retained fixture \(directory)")
    try FileManager.default.removeItem(atPath: directory)
}

@Test(.enabled(if: nativeComposeEngineEnabled))
func nativeDockAirComposeExternalResources() async throws {
    let runtime = try await NativeRuntime()
    for ref in ["alpine:3.22", "python:3.12-alpine", serviceDNSImage] { _ = try await runtime.image(ref) }
    let before = try await capturePhase2Profile(runtime)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let dir = try temporaryDirectory()
    let config = dir + "/client"
    try privateDirectory(config + "/cli-plugins")
    try FileManager.default.createSymbolicLink(
        atPath: config + "/cli-plugins/docker-compose",
        withDestinationPath: try executablePath("docker-compose"))
    let socket = dir + "/docker.sock"
    var env = ProcessInfo.processInfo.environment.filter {
        !["DOCKER_", "DOCKAIR_", "COMPOSE_"].contains(where: $0.key.hasPrefix)
    }
    env["DOCKER_CONFIG"] = config
    env["DOCKER_HOST"] = "unix://" + socket
    let cli = ProcessRunner(
        binary: ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"]
            ?? root.appendingPathComponent("bin/dockair").path, environment: env)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: env)
    let project = "ext-" + String(newID().prefix(10))
    let net = project + "-net"
    let volume = project + "-data"
    let provider = project + "-origin"
    let app = project + "-app-1"
    let file = dir + "/compose.yaml"
    try Data(
        """
        services:
          app:
            image: alpine:3.22
            pull_policy: never
            command: [sleep, '300']
            networks: [provided]
            volumes: [files:/shared]
        networks:
          provided: {external: true, name: \(net)}
        volumes:
          files: {external: true, name: \(volume)}
        """.utf8
    ).write(to: URL(fileURLWithPath: file))
    let daemon = ["--data-dir", dir + "/state", "--socket", socket]
    let compose = ["compose", "--socket", socket, "-p", project, "-f", file]
    let up = compose + ["up", "-d", "--wait"]
    let down = compose + ["down", "--volumes"]
    func command(_ args: [String]) async throws -> String {
        String(decoding: try await docker.checked(args, timeout: .seconds(120)), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func stopPrivateGateway() async throws {
        _ = try await cli.checked(["stop"] + daemon)
        // The shared bridge anchor intentionally outlives a normal gateway stop. Only retire
        // one this private fixture created, as identified by its labels and exact config mount.
        if before.containers[defaultAnchorName] == nil,
            let anchor = try await runtime.containers().first(where: { $0["id"].string == defaultAnchorName })
        {
            let owner = try Gateway(store: Store(directory: dir + "/state"), runtime: runtime)
            if await owner.ownsLocalDefaultAnchor(anchor) { try await runtime.delete(defaultAnchorName, force: true) }
        }
    }
    do {
        _ = try await cli.checked(["start"] + daemon, timeout: .seconds(90))
        let status = try await requestDaemon(socket: socket, path: "/dockair/status")
        let capabilities = try JSON.decode(status.body)
        try #require(status.status == 200 && capabilities["composeExternalVolumeProtection"].bool)
        let netID = try await command(["network", "create", "--label", "provider=origin", net])
        _ = try await command(["volume", "create", "--opt", "type=directory", "--label", "provider=origin", volume])
        let originID = try await command([
            "run", "--detach", "--pull=never", "--network", net, "--network-alias", "origin", "--name", provider,
            "--volume", volume + ":/srv", "python:3.12-alpine", "sh", "-ec",
            #"printf %s "$1" >/srv/proof; exec python3 -m http.server 8090 --directory /srv"#, "--", project,
        ])
        let originControl = try await command([
            "exec", provider, "python3", "-c",
            "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:8090/proof', timeout=4).read().decode())",
        ])
        try #require(originControl == project)
        let originVolume = try JSON.decode(try await docker.checked(["volume", "inspect", volume]))
        _ = try await cli.checked(up, timeout: .seconds(120))
        let appID = try await command(["inspect", "--format", "{{.Id}}", app])
        try #require(try await command(["exec", app, "cat", "/shared/proof"]) == project)
        let originNetworks = try await command(["inspect", "--format", "{{json .NetworkSettings.Networks}}", provider])
        try #require(
            try JSON.decode(Data(originNetworks.utf8))[net]["Aliases"].strings.contains("origin"), "\(originNetworks)")
        let deadline = ContinuousClock.now + .seconds(12)
        var response = ""
        repeat {
            let probe = try await docker.run(["exec", app, "wget", "-T", "2", "-qO-", "http://origin:8090/proof"])
            response = String(decoding: probe.stdout + probe.stderr, as: UTF8.self)
            if probe.code == 0 && response == project { break }
            try await Task.sleep(for: .milliseconds(300))
        } while ContinuousClock.now < deadline
        if response != project {
            let resolver = try await command(["exec", app, "cat", "/etc/resolv.conf"])
            let lookup = try await docker.run(["exec", app, "nslookup", "origin"])
            throw APIError(
                502,
                "external network peer failed: \(response) \(resolver) \(String(decoding: lookup.stdout + lookup.stderr, as: UTF8.self))"
            )
        }
        _ = try await command(["exec", app, "sh", "-ec", "cp /shared/proof /shared/ack"])
        _ = try await cli.checked(up, timeout: .seconds(120))
        try #require(try await command(["inspect", "--format", "{{.Id}}", app]) == appID)
        _ = try await cli.checked(down, timeout: .seconds(120))
        _ = try await cli.checked(down, timeout: .seconds(120))
        try #require(try await command(["inspect", "--format", "{{.Id}}", provider]) == originID)
        try #require(try await command(["network", "inspect", "--format", "{{.Id}}", net]) == netID)
        let survivingVolume = try JSON.decode(try await docker.checked(["volume", "inspect", volume]))
        try #require(survivingVolume == originVolume)
        try #require(try await command(["exec", provider, "cat", "/srv/ack"]) == project)
        let members = try await command(["network", "inspect", "--format", "{{len .Containers}}", net])
        try #require(members == "1")
        _ = try await command(["rm", "--force", provider])
        _ = try await command(["volume", "rm", volume])
        _ = try await command(["network", "rm", net])
        try await stopPrivateGateway()
    } catch {
        _ = try? await cli.run(down)
        _ = try? await docker.run(["rm", "--force", "--volumes", app, provider])
        _ = try? await docker.run(["volume", "rm", volume])
        _ = try? await docker.run(["network", "rm", net])
        try? await stopPrivateGateway()
        if try await capturePhase2Profile(runtime) == before { try FileManager.default.removeItem(atPath: dir) }
        throw error
    }
    try #require(try await capturePhase2Profile(runtime) == before, "Retained \(dir)")
    try FileManager.default.removeItem(atPath: dir)
    print(
        "Provider HTTP and stored data reached the consumer. Two down --volumes calls preserved provider, network, volume and written data."
    )
}
