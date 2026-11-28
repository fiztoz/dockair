import Foundation
import Testing

@testable import DockAirCore

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil && (try? executablePath("docker-buildx")) != nil))
func composeInlineDockerfileMatchesUpstreamBuildSubset() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    // docker/compose v5.8.0, internal/e2e/testdata/TestBuildSubset/compose.yaml
    let upstream = """
        services:
          main:
            build:
              dockerfile_inline: |
                FROM alpine
            entrypoint: ["echo", "Hello from main"]
            depends_on:
              - dep1

          dep1:
            build:
              dockerfile_inline: |
                FROM alpine
            entrypoint: ["echo", "Hello from dep1"]

        """
    let file = directory + "/compose.yaml"
    try Data(upstream.utf8).write(to: URL(fileURLWithPath: file))
    let docker = try isolatedBuildxClient(directory: directory, socket: directory + "/absent.sock")
    let compose = ProcessRunner(binary: try executablePath("docker-compose"), environment: docker.environment)
    let options = ["-f", file, "-p", "upstream"]
    let model = try ComposeProject(config: await compose.checked(options + ["config", "--format", "json"]))
    let bake = try JSON.decode(await compose.checked(options + ["build", "--print"]))
    #expect(model.services.map(\.name) == ["dep1", "main"])
    for service in model.services {
        let build = try #require(service.build)
        let upstreamRecipe = try #require(bake["target"][service.name]["dockerfile-inline"].optionalString)
        #expect(build.inlineDockerfile == Data(upstreamRecipe.utf8))
        #expect(upstreamRecipe == "FROM alpine\n")
        #expect(build.arguments(image: service.image).suffix(3) == ["--file", "-", directory])
    }
}

@Test func composeInlineDockerfileConflictsAndByteIdentity() throws {
    func model(_ recipe: JSON, file: JSON = nil) throws -> ComposeBuild {
        try ComposeBuild(
            ["context": "/checkout", "dockerfile_inline": recipe, "dockerfile": file],
            servicePlatform: "", secrets: [:])
    }
    let first = try model("FROM scratch\n# \u{e9}\n")
    let same = try model("FROM scratch\n# \u{e9}\n")
    let differentlyEncoded = try model("FROM scratch\n# e\u{301}\n")
    #expect(first.hasSameInputs(as: same))
    #expect(!first.hasSameInputs(as: differentlyEncoded))
    #expect(try !first.hasSameInputs(as: model("FROM scratch\n# \u{e9}")))
    #expect(try model("\n").inlineDockerfile == Data("\n".utf8))
    #expect(try model("").inlineDockerfile == nil)
    #expect(
        try model("", file: "Dockerfile.custom").arguments(image: "example").suffix(2) == [
            "/checkout/Dockerfile.custom", "/checkout",
        ])
    #expect(throws: APIError.self) { try model("FROM scratch", file: "Dockerfile") }
    #expect(throws: APIError.self) { try model(5) }
    #expect(throws: APIError.self) {
        func service(_ name: String, _ recipe: String) throws -> ComposeService {
            let json: JSON = [
                "name": "overlap",
                "services": .object([
                    name: [
                        "image": "repo/shared:inline",
                        "build": ["context": "/checkout", "dockerfile_inline": .string(recipe)],
                    ]
                ]),
            ]
            return try #require(try ComposeProject(config: json.data()).services.first)
        }
        _ = try ComposeBuildOutputs([service("a", "FROM scratch\n# first"), service("b", "FROM scratch\n# second")])
    }
}

@Test(.enabled(if: (try? executablePath("docker-compose")) != nil))
func composeInlineDockerfileFromStdinPreservesRecipeAndContext() async throws {
    try await withReplicaFixture { store, _, _, socket in
        let directory = URL(fileURLWithPath: socket).deletingLastPathComponent()
        let context = directory.appendingPathComponent("source with space")
        try privateDirectory(context.path)
        let preamble = "FROM scratch\n" + String(repeating: "#   some recipe text without truncation \n", count: 3500)
        let composeRecipe = preamble + "# \u{e9}  $$HOME  $${NAME}  ${INLINE_VALUE}"
        let expected = Data((preamble + "# \u{e9}  $HOME  ${NAME}  resolved").utf8)
        let model: JSON = [
            "services": [
                "app": ["build": ["context": .string(context.path), "dockerfile_inline": .string(composeRecipe)]]
            ]
        ]
        let source = directory.appendingPathComponent("stdin.json")
        try model.data().write(to: source)
        let fake = directory.appendingPathComponent("docker")
        try Data(
            """
            #!/bin/sh
            [ "$1" = --host ] || exit 80
            shift 2
            case "$1" in
              compose) shift; exec "$COMPOSE_PLUGIN" "$@" ;;
              buildx) printf '%s\\n' "$@" > "$CAPTURE.args"; exec cat > "$CAPTURE" ;;
              *) exit 82 ;;
            esac
            """.utf8
        ).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        var env = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("COMPOSE_") && !$0.key.hasPrefix("DOCKER_")
        }
        env["PATH"] = directory.path + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        env["INLINE_VALUE"] = "resolved"
        env["COMPOSE_PLUGIN"] = try executablePath("docker-compose")
        let capture = directory.appendingPathComponent("captured")
        env["CAPTURE"] = capture.path
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let runner = ProcessRunner(binary: root.appendingPathComponent(".build/debug/dockair").path, environment: env)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        _ = try await runner.checked(
            ["compose", "--socket", socket, "-p", "inline", "-f", "-", "build", "app"], stdin: input)
        #expect(try Data(contentsOf: capture) == expected)
        let args = try String(contentsOfFile: capture.path + ".args", encoding: .utf8).split(separator: "\n").map(
            String.init)
        #expect(args.suffix(3) == ["--file", "-", context.path])
        #expect(try FileManager.default.contentsOfDirectory(atPath: context.path).isEmpty)
        #expect(store.snapshot().containers.isEmpty)
    }
}
