import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil && (try? executablePath("docker-buildx")) != nil))
func composeBuildCachesMatchResolvedBakeEntries() async throws {
    let directory = URL(fileURLWithPath: try temporaryDirectory())
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("compose.json")
    let first = "registry.example:5000/team/app:base"
    let second = "team/app:branch"
    let localFrom = #"type=local,"src=./previous, ""one""",tag=a=b"#
    let localTo = #"mode=max,type=local,"dest=./next, ""two""""#
    let imports = [
        first + "," + second, "type=registry,ref=" + second, localFrom,
        #""src=./previous, ""one""",tag=a=b,TYPE=local"#, "",
    ]
    let exports = [localTo, first, "type=registry,ref=" + first, "type=inline", "type=inline"]
    let recipe: JSON = ["context": ".", "cache_from": .strings(imports), "cache_to": .strings(exports)]
    let model: JSON = ["services": ["app": ["image": "cache-example", "build": recipe]]]
    try model.data().write(to: file)
    var env = ProcessInfo.processInfo.environment.filter {
        !$0.key.hasPrefix("COMPOSE_") && !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("BUILDX_")
    }
    env["DOCKER_HOST"] = "unix:///dev/null/disabled.sock"
    let compose = ProcessRunner(binary: try executablePath("docker-compose"), environment: env)
    let buildx = ProcessRunner(binary: try executablePath("docker-buildx"), environment: env)
    let args = ["-f", file.path, "-p", "cacheopts"]
    let config = try await compose.checked(args + ["config", "--format", "json"])
    let service = try #require(try ComposeProject(config: config).services.first)
    let build = try #require(service.build)
    let command = build.arguments(image: service.image)
    func values(_ flag: String) -> [String] {
        zip(command, command.dropFirst()).compactMap { $0.0 == flag ? $0.1 : nil }
    }
    #expect(values("--cache-from") == [first, second, localFrom])
    #expect(values("--cache-to") == [localTo, first, "type=inline"])

    // Compare the full ordered lists after the installed Bake parser expands references,
    // decodes quoting, and merges duplicates. The disabled socket makes this entirely offline.
    var plan = try JSON.decode(try await compose.checked(args + ["build", "--print"]))
    #expect(plan["target"]["app"]["cache-from"].strings == imports)
    #expect(plan["target"]["app"]["cache-to"].strings == exports)
    let bakeFile = directory.appendingPathComponent("bake.json")
    let printArgs = ["bake", "-f", bakeFile.path, "--print"]
    try plan.data().write(to: bakeFile)
    let reference = try JSON.decode(try await buildx.checked(printArgs))["target"]["app"]
    for field in ["cache-from", "cache-to"] { plan["target"]["app"][field] = .strings(values("--" + field)) }
    try plan.data().write(to: bakeFile)
    let actual = try JSON.decode(try await buildx.checked(printArgs))["target"]["app"]
    #expect(actual["cache-from"] == reference["cache-from"] && actual["cache-to"] == reference["cache-to"])
    #expect(actual["cache-from"].array.last?["src"].string == #"./previous, "one""#)
    #expect(actual["cache-to"].array.first?["dest"].string == #"./next, "two""#)
}

@Test func composeBuildCacheRejectsMalformedValuesAndSeparatesBuildPolicies() throws {
    let base: JSON = ["context": "/cache-project"]
    let unconfigured = try ComposeBuild(base, servicePlatform: "", secrets: [:])
    for field in ["cache_from", "cache_to"] {
        for bad: JSON in [
            "short/ref", ["type": "registry"], [1], ["foo=bar"], ["type="], ["type=local,missing-value"],
            [#"src="a,b",type=local"#], [#"type=local,"src=unterminated"#], ["type=local,src=bad\0"],
        ] {
            var recipe = base
            recipe[field] = bad
            #expect(throws: APIError.self) { try ComposeBuild(recipe, servicePlatform: "", secrets: [:]) }
        }
        var recipe = base
        recipe[field] = ["type=inline"]
        #expect(try !unconfigured.hasSameInputs(as: ComposeBuild(recipe, servicePlatform: "", secrets: [:])))
    }
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeBuildCLINamesOnlyRequestedRecipesWithoutRuntimeDependencies() async throws {
    try await withReplicaFixture { store, runtime, _, socket in
        let directory = URL(fileURLWithPath: socket).deletingLastPathComponent()
        let yaml = directory.appendingPathComponent("compose.yaml")
        try Data(
            """
            services:
              app:
                profiles: [tools]
                image: selection/app
                build: {context: ./app, tags: [selection/alias]}
                env_file: missing-runtime.env
                depends_on: [database]
              database:
                image: selection/database
                build: {context: ./database, secrets: [unavailable]}
              plain:
                profiles: [tools]
                image: selection/alias
                depends_on: [app]
              other:
                image: selection/other
                build: ./other
              linked:
                build: {context: ./app, additional_contexts: {seed: "service:producer"}}
              producer:
                profiles: [private-build]
                build: ./base
            secrets:
              unavailable: {file: ./absent-secret}
            """.utf8
        ).write(to: yaml)
        let wrapper = directory.appendingPathComponent("docker")
        let capture = directory.appendingPathComponent("builds")
        try Data().write(to: capture)
        // Use the installed plugin for canonical configuration. Record each Buildx context
        // and reject every other Docker operation so this test never builds or starts a guest.
        try Data(
            """
            #!/bin/sh
            [ "$1" = --host ] || exit 80
            shift 2
            case "$1" in
              compose) shift; exec "$COMPOSE_PLUGIN" "$@" ;;
              buildx)
                if [ "$2" = bake ]; then cat > "$CAPTURE_BAKE"; exit $?; fi
                [ "$2" = build ] || exit 81
                for context do :; done
                printf '%s\\n' "${context##*/}" >> "$CAPTURE_BUILDS"
                ;;
              *) exit 82 ;;
            esac
            """.utf8
        ).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        var env = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("DOCKER_") && !$0.key.hasPrefix("COMPOSE_")
        }
        env["PATH"] = directory.path + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        env["COMPOSE_PLUGIN"] = try executablePath("docker-compose")
        env["CAPTURE_BUILDS"] = capture.path
        let bakeFile = directory.appendingPathComponent("bake.json")
        env["CAPTURE_BAKE"] = bakeFile.path
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let cli = ProcessRunner(binary: repo.appendingPathComponent(".build/debug/dockair").path, environment: env)
        let base = ["compose", "--socket", socket, "-p", "selection", "-f", yaml.path, "build"]
        let unknown = try await cli.run(base + ["app", "absent"])
        #expect(
            unknown.code != 0 && String(decoding: unknown.stderr, as: UTF8.self).contains("no such service: absent"))
        _ = try await cli.checked(base + ["app", "other", "app"])
        // An image-only selection is a no-op even when a runtime dependency produces that tag.
        _ = try await cli.checked(base + ["--profile", "tools", "plain"])
        let stdin = Pipe()
        defer { try? stdin.fileHandleForReading.close() }
        try stdin.fileHandleForWriting.write(contentsOf: Data(contentsOf: yaml))
        try stdin.fileHandleForWriting.close()
        _ = try await cli.checked(
            ["compose", "--socket", socket, "-p", "selection", "-f", "-", "build", "linked"],
            stdin: stdin.fileHandleForReading)
        let linked = try JSON.decode(Data(contentsOf: bakeFile))
        #expect(Set(linked["target"].object.keys) == ["linked", "producer"])
        #expect(linked["target"]["linked"]["contexts"]["seed"] == "target:producer")
        let contexts = try String(contentsOf: capture, encoding: .utf8).split(separator: "\n")
        #expect(contexts.sorted() == ["app", "other"])

        // Python/PostgreSQL Dev Containers build an editor that shares the database's
        // network namespace when started. Its runtime env file and DB image are not build inputs.
        let sharedNamespace = """
            services:
              app:
                network_mode: service:db
                env_file: missing-runtime.env
                build: {context: ./app, additional_contexts: {seed: 'service:producer'}}
              db: {image: postgres}
              producer: {profiles: [inputs], build: ./base}
              debug: {profiles: [tools], build: ./debug}
              broken: {profiles: [invalid], build: {context: ./bad, ulimits: {nofile: 300}}}
            """
        let source = Data(sharedNamespace.utf8)
        try source.write(to: yaml)
        try Data().write(to: capture)
        try FileManager.default.removeItem(at: bakeFile)
        let pipe = Pipe()
        defer { try? pipe.fileHandleForReading.close() }
        try pipe.fileHandleForWriting.write(contentsOf: source)
        try pipe.fileHandleForWriting.close()
        _ = try await cli.checked(
            ["compose", "--socket", socket, "-p", "selection", "-f", "-", "build"], stdin: pipe.fileHandleForReading)
        let active = try JSON.decode(Data(contentsOf: bakeFile))
        #expect(Set(active["target"].object.keys) == ["app", "producer"])
        #expect(active["target"]["app"]["contexts"]["seed"] == "target:producer")
        #expect(try Data(contentsOf: capture).isEmpty)
        _ = try await cli.checked(base + ["--profile", "tools"])
        #expect(try String(contentsOf: capture, encoding: .utf8) == "debug\n")
        let invalid = try await cli.run(base + ["--profile", "invalid"])
        #expect(invalid.code != 0 && String(decoding: invalid.stderr, as: UTF8.self).contains("ulimits"))
        #expect(try String(contentsOf: capture, encoding: .utf8) == "debug\n")

        for noBuilds in [
            "services:\n  db: {image: postgres, platform: linux/386}\n",
            "services:\n  optional: {profiles: [tools], build: .}\n",
        ] {
            try Data(noBuilds.utf8).write(to: yaml)
            let output = try await cli.checked([
                "compose", "--socket", "/dev/null/offline", "-p", "selection", "-f", yaml.path, "build",
            ])
            #expect(String(decoding: output, as: UTF8.self).contains("No services to build"))
        }
        #expect(await runtime.imageLookups.isEmpty)
        #expect(store.snapshot().containers.isEmpty && store.snapshot().networks.isEmpty)
    }
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeBuildAttestationsMatchComposeBake() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let file = directory + "/compose.json"
    let client = ProcessRunner(binary: try executablePath("docker-compose"))
    let args = ["-f", file, "-p", "attests"]
    for (provenance, sbom): (JSON, JSON) in [
        (true, false), (false, true), ("true", "false"), ("", ""), ("", true),
        ("mode=max", "generator=docker/buildkit-syft-scanner:stable-1"),
    ] {
        let build: JSON = ["context": ".", "provenance": provenance, "sbom": sbom]
        let model: JSON = ["services": ["app": ["image": "fixture/app", "network_mode": "none", "build": build]]]
        try model.data().write(to: URL(fileURLWithPath: file))
        let rendered = try await client.checked(args + ["config", "--format", "json"])
        let service = try #require(try ComposeProject(config: rendered).services.first)
        let actual = try #require(service.build?.arguments(image: service.image))
        let attests = zip(actual, actual.dropFirst()).compactMap { $0.0 == "--attest" ? $0.1 : nil }
        let bake = try JSON.decode(try await client.checked(args + ["build", "--print"]))
        #expect(attests == bake["target"]["app"]["attest"].strings)
    }
    let base: JSON = ["context": .string(directory), "sbom": true]
    let enabled = try ComposeBuild(base, servicePlatform: "", secrets: [:])
    var changed = base
    changed["sbom"] = false
    #expect(try !enabled.hasSameInputs(as: ComposeBuild(changed, servicePlatform: "", secrets: [:])))
    for bad: JSON in [.null, 42, ["mode=max"], ["mode": "max"], "mode=max\0"] {
        changed["provenance"] = bad
        #expect(throws: APIError.self) { try ComposeBuild(changed, servicePlatform: "", secrets: [:]) }
    }
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeBuildSecretsMatchComposeBakeAndStayOutOfServiceConfig() async throws {
    let work = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: work) }
    let yaml = """
        services:
          app:
            build:
              context: .
              secrets:
                - token
                - source: other
                  target: npm
        secrets:
          token: {name: differently-named-resource, file: ./token}
          other: {file: ./other}
        """
    let file = work + "/compose.yaml"
    try Data(yaml.utf8).write(to: URL(fileURLWithPath: file))
    let compose = ProcessRunner(binary: try executablePath("docker-compose"))
    let args = ["-f", file, "-p", "grants"]
    let config = try await compose.checked(args + ["config", "--format", "json"])
    let project = try ComposeProject(config: config)
    let service = try #require(project.services.first)
    let build = try #require(service.build)
    let actual = build.arguments(image: service.image)
    let secretArgs = zip(actual, actual.dropFirst()).compactMap { $0.0 == "--secret" ? $0.1 : nil }
    let bake = try JSON.decode(try await compose.checked(args + ["build", "--print"]))
    #expect(!secretArgs.isEmpty && Set(secretArgs) == Set(bake["target"]["app"]["secret"].strings))
    #expect(service.fileGrants.isEmpty && service.config["HostConfig"]["Mounts"] == .null)
    #expect(throws: APIError.self) { try build.validateSecretFiles() }
    for name in ["other", "token"] { try Data(newID().utf8).write(to: URL(fileURLWithPath: work + "/" + name)) }
    try build.validateSecretFiles()
    var modified = try JSON.decode(config)
    modified["secrets"]["token"]["file"] = .string(work + "/one,\"two\"")
    let escaped = try #require(
        try ComposeProject(config: modified.data()).services.first?.build?.arguments(image: service.image))
    #expect(escaped.contains("id=token,type=file,\"src=" + work + "/one,\"\"two\"\"\""))
    modified["services"]["app"]["build"]["secrets"] = [["source": "missing"]]
    #expect(throws: APIError.self) { try ComposeProject(config: modified.data()) }
    modified["services"]["app"]["build"]["secrets"] = [
        ["source": "other", "target": "same"], ["source": "token", "target": "same"],
    ]
    #expect(throws: APIError.self) { try ComposeProject(config: modified.data()) }
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeProjectBuildTranslatesCanonicalLocalDockerfile() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let context = directory + "/local build"
    try privateDirectory(context)
    let source = """
        services:
          app:
            network_mode: none
            platform: linux/arm64
            pull_policy: build
            build:
              context: ./local build
              dockerfile: ../Dockerfile.dev
              target: final
              args:
                VERSION: "v1 with spaces"
                EMPTY: ""
              labels:
                com.example.note: "a,b"
              tags: [custom/app:extra]
              network: none
              pull: true
              no_cache: true
              shm_size: 64mb
        """
    let path = directory + "/compose.yaml"
    try Data(source.utf8).write(to: URL(fileURLWithPath: path))
    let compose = ProcessRunner(binary: try executablePath("docker-compose"))
    let args = ["-f", path, "-p", "build-fixture", "config"]
    let canonical = try await compose.checked(args + ["--format", "json"])
    let project = try ComposeProject(config: canonical)
    let service = try #require(project.services.first)
    let expectedTag = String(decoding: try await compose.checked(args + ["--images"]), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(service.image == expectedTag && expectedTag == "build-fixture-app")
    #expect(!service.hasExplicitImage && service.config["Image"].string == expectedTag)
    #expect(service.platform == "linux/arm64" && service.pullPolicy == .build)
    let build = try #require(service.build)
    #expect(
        build.arguments(image: service.image) == [
            "buildx", "build", "--load", "--builder", "default", "--tag", expectedTag,
            "--tag", "custom/app:extra", "--file", directory + "/Dockerfile.dev", "--platform", "linux/arm64",
            "--build-arg", "EMPTY=", "--build-arg", "VERSION=v1 with spaces", "--label", "com.example.note=a,b",
            "--network", "none", "--shm-size", "67108864", "--target", "final", "--pull", "--no-cache", context,
        ])
}

@Test func composeStandaloneBuildForwards386AsAnArtifactPlatform() throws {
    var model: JSON = [
        "name": "platforms",
        "services": [
            "app": [
                "image": "platforms/app", "platform": "linux/386", "network_mode": "none",
                "build": ["context": "/source"],
            ]
        ],
    ]
    let data = try model.data()
    for project in [
        try ComposeProject.buildProject(config: data), try ComposeProject.buildProject(config: data, names: ["app"]),
    ] {
        let service = try #require(project.services.first)
        let build = try #require(service.build)
        #expect(service.platform == "linux/386")
        #expect(build.arguments(image: service.image).suffix(3) == ["--platform", "linux/386", "/source"])
    }
    #expect(throws: APIError.self) { try ComposeProject(config: data) }

    model["services"]["app"]["build"]["platforms"] = ["linux/386", "linux/arm64/v8", "linux/386"]
    let service = try #require(try ComposeProject.buildProject(config: model.data()).services.first)
    let build = try #require(service.build)
    var grants = Set<String>()
    #expect(
        try build.bakeTarget(tags: [service.image], names: [:], grants: &grants)["platforms"] == [
            "linux/386", "linux/arm64",
        ])
    for rejected: JSON in [["linux/arm64"], ["linux/386", "unsupported/unsupported"]] {
        model["services"]["app"]["build"]["platforms"] = rejected
        #expect(throws: APIError.self) { try ComposeProject.buildProject(config: model.data()) }
    }
}

@Test func composeProfiledBuildContextUsesTheInvokingProjectsPlatformScope() throws {
    var config: JSON = [
        "name": "platforms",
        "services": [
            "app": [
                "build": ["context": "/app", "additional_contexts": ["base": "service:base"]],
                "network_mode": "none",
            ]
        ],
    ]
    let active = try config.data()
    config["services"]["base"] = ["platform": "linux/386", "build": ["context": "/base"]]
    let all = try config.data()
    var project = try ComposeProject.buildProject(config: active)
    try project.includeBuildProviders(from: all)
    #expect(project.buildProviders.map(\.platform) == ["linux/386"])
    var runtime = try ComposeProject(config: active)
    #expect(throws: APIError.self) { try runtime.includeBuildProviders(from: all) }
}

@Test func composeProjectBuildValidatesPlatformsPoliciesAndOutputsBeforeUse() throws {
    func service(_ build: JSON, image: JSON = "demo/app:dev", policy: String = "", platform: String = "") throws
        -> ComposeService
    {
        let model: JSON = [
            "name": "demo",
            "services": [
                "app": [
                    "build": build, "image": image, "network_mode": "none", "pull_policy": .string(policy),
                    "platform": .string(platform),
                ]
            ],
        ]
        return try #require(try ComposeProject(config: model.data()).services.first)
    }
    let context: JSON = [
        "context": "/source", "args": ["INHERIT": nil], "tags": ["demo/app:dev", "demo/app:extra", "demo/app:extra"],
    ]
    let named = try service(context)
    #expect(named.hasExplicitImage && named.image == "demo/app:dev")
    let build = try #require(named.build)
    #expect(
        build.arguments(image: named.image) == [
            "buildx", "build", "--load", "--builder", "default", "--tag", "demo/app:dev",
            "--tag", "demo/app:extra", "--file", "/source/Dockerfile", "--build-arg", "INHERIT", "/source",
        ])
    let entitled = try #require(
        try service([
            "context": "/source", "network": "host", "privileged": true,
            "entitlements": ["security.insecure", "network.host", "network.host"],
        ]).build)
    let args = entitled.arguments(image: named.image, builder: "isolated-worker")
    #expect(args.starts(with: ["buildx", "build", "--load", "--builder", "isolated-worker"]))
    #expect(
        args.suffix(7) == ["--network", "host", "--allow", "network.host", "--allow", "security.insecure", "/source"])
    #expect(try service(context, policy: "if_not_present").pullPolicy == .missing)
    #expect(try service(.null, policy: "never").pullPolicy == .never)
    #expect(try service(.null, policy: "always").pullPolicy == .always)
    #expect(throws: APIError.self) { try service(.null, policy: "build") }
    #expect(throws: APIError.self) { try service(.null, image: .null) }
    #expect(throws: APIError.self) { try service(context, policy: "hourly") }
    let pin = "demo/app@sha256:" + String(repeating: "a", count: 64)
    #expect(throws: APIError.self) { try service(context, image: .string(pin)) }
    let matrix: JSON = ["context": "/source", "platforms": ["linux/amd64", "linux/arm64/v8", "linux/arm64"]]
    for platform in ["", "linux/arm64", "linux/amd64"] {
        let service = try service(matrix, platform: platform)
        let args = try #require(service.build?.arguments(image: service.image))
        #expect(args.suffix(3) == ["--platform", "linux/amd64,linux/arm64", "/source"])
        #expect(service.platform == platform)
    }
    for invalid: JSON in [
        ["context": "relative"], ["context": "https://example.invalid/source.git"],
        ["context": "/tmp", "dockerfile": "Dockerfile.dev", "dockerfile_inline": "FROM scratch"],
        ["context": "/tmp", "platforms": ["linux/arm64", ""]],
        ["context": "/tmp", "platforms": ["linux/386"]],
        ["context": "/tmp", "tags": [.string(pin)]], ["context": "/tmp", "args": ["BAD=KEY": "v"]],
        ["context": "/tmp", "network": "other-network"],
        ["context": "/tmp", "entitlements": ["fs.read=/tmp"]],
        ["context": "/tmp", "privileged": "true"],
    ] {
        #expect(throws: APIError.self) { try service(invalid) }
    }
    #expect(throws: APIError.self) {
        try service(["context": "/tmp", "platforms": ["linux/arm64"]], platform: "linux/amd64")
    }
}
