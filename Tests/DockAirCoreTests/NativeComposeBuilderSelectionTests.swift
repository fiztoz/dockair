import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_BUILD_ENTITLEMENTS"] == "1"))
func nativeDockAirComposeSelectsBuilderAndEnforcesEntitlements() async throws {
    let environment = ProcessInfo.processInfo.environment
    try #require(environment["DOCKAIR_INIT_IMAGE"] == nil, "Run using the stock Apple guest")
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary = environment["DOCKAIR_TEST_BINARY"] ?? repo.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let runtime = try await NativeRuntime()
    for ref in [pinnedBuilderImage, pinnedVminitImage] { _ = try await runtime.image(ref) }
    let baseline = try await capturePhase2Profile(runtime)
    let project = "builder-" + newID().prefix(12)
    let owner = "test.dockair.builder-selection"
    let allowed = project + "-allow"
    let restricted = project + "-deny"
    let app = project + "-run"
    let baseTag = "dockair.invalid/" + project + ":base"
    let childTag = "dockair.invalid/" + project + ":child"
    for name in [allowed, restricted, app] { try #require(baseline.containers[name] == nil) }
    for tag in [baseTag, childTag] { try #require(!baseline.images.contains { $0.hasPrefix(tag + "|") }) }
    let directory = try temporaryDirectory()
    let context = directory + "/context"
    let config = directory + "/docker-config"
    let socket = directory + "/docker.sock"
    let composeFile = directory + "/compose.yaml"
    try privateDirectory(context)
    try privateDirectory(config + "/cli-plugins")
    for name in ["docker-buildx", "docker-compose"] {
        try FileManager.default.createSymbolicLink(
            atPath: config + "/cli-plugins/" + name, withDestinationPath: try executablePath(name))
    }
    var clean = environment.filter { key, _ in
        !["DOCKER_", "DOCKAIR_", "COMPOSE_", "BUILDKIT_", "BUILDX_"].contains(where: key.hasPrefix)
    }
    clean["DOCKER_CONFIG"] = config
    clean["DOCKER_HOST"] = "unix://" + socket
    clean["DOCKAIR_DEFAULT_NETWORK_ANCHOR"] = "0"
    let cli = ProcessRunner(binary: binary, environment: clean)
    let docker = ProcessRunner(binary: try executablePath("docker"), environment: clean)
    let apple = ProcessRunner(binary: try executablePath("container"))
    let gateway = ["--socket", socket, "--data-dir", directory + "/state"]
    var transports: [BuildKitServer] = []
    var gatewayStarted = false

    func checkout(requestHostNetwork: Bool, privileged: Bool = false) throws {
        let yaml = """
            services:
              base:
                image: \(baseTag)
                network_mode: none
                build:
                  context: ./context
                  dockerfile: Dockerfile
                  provenance: false
                  \(requestHostNetwork ? "network: host" : "network: none")
              child:
                image: \(childTag)
                network_mode: none
                build:
                  context: ./context
                  dockerfile: Child.Dockerfile
                  provenance: false
                  \(privileged ? "privileged: true" : "entitlements: [security.insecure]")
                  additional_contexts:
                    seed: service:base
            """
        try Data(yaml.utf8).write(to: URL(fileURLWithPath: composeFile))
    }
    func build(
        _ service: String, environmentBuilder: String, flag: String? = nil, denies entitlement: String? = nil
    ) async throws {
        var env = clean
        env["BUILDX_BUILDER"] = environmentBuilder
        let args =
            ["compose", "--socket", socket, "-p", project, "-f", composeFile, "build"]
            + (flag.map { ["--builder", $0] } ?? []) + [service]
        let result = try await ProcessRunner(binary: binary, environment: env).run(args, timeout: .seconds(180))
        let log = String(decoding: result.stdout + result.stderr, as: UTF8.self)
        if let entitlement {
            try #require(result.code != 0)
            try #require(
                log.contains("granting entitlement \(entitlement) is not allowed by build daemon configuration"),
                Comment(rawValue: "Expected BuildKit to deny \(entitlement): " + String(log.suffix(3000))))
            print("compose-builder-denied \(service) \(entitlement) by \(flag ?? environmentBuilder)")
        } else {
            try #require(result.code == 0, Comment(rawValue: String(log.suffix(3500))))
        }
    }
    func loadedProof(_ tag: String) async throws -> [String] {
        let output = try await docker.checked(
            [
                "run", "--rm", "--pull", "never", "--network", "none", "--label", owner + "=" + project, "--name", app,
                tag,
            ],
            timeout: .seconds(90))
        let words = String(decoding: output, as: UTF8.self).split(whereSeparator: \.isWhitespace).map(String.init)
        try #require(words.count == (tag == baseTag ? 4 : 5))
        try #require(words[0] == project && UUID(uuidString: words[1]) != nil && UUID(uuidString: words[2]) != nil)
        try #require(words[3].hasPrefix("net:[") && words[3].hasSuffix("]"))
        if tag == childTag { try #require(words[4] == "linked-child") }
        return Array(words.prefix(4))
    }
    func workerInfo(_ worker: String, _ arguments: [String]) async throws -> String {
        let output = try await apple.checked(["exec", worker] + arguments)
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func cleanup() async throws {
        for transport in transports { await transport.stop() }
        if gatewayStarted {
            if let item = try await runtime.containers().first(where: { $0["id"].string == app }) {
                try #require(item["configuration"]["labels"][owner].string == project)
                _ = try await docker.checked(["rm", "-f", "-v", app])
            }
            _ = try await cli.checked(["stop"] + gateway)
        }
        for name in [allowed, restricted] {
            if let item = try await runtime.containers().first(where: { $0["id"].string == name }) {
                try #require(item["configuration"]["labels"][owner].string == project)
                try await runtime.delete(name, force: true)
            }
        }
        let refs = try await runtime.imageReferenceNames()
        for tag in [childTag, baseTag] where refs.contains(tag) {
            try #require(
                imageVariant(try await runtime.image(tag))?["config"]["config"]["Labels"][owner].string == project)
            try await runtime.untagImage(tag)
        }
        try #require(try await capturePhase2Profile(runtime) == baseline, "Native inventory changed: \(directory)")
    }

    do {
        try await compileLinuxProbes(
            #"""
            package main
            import ("fmt"; "os"; "strings")
            func file(path string) string {
                b, err := os.ReadFile(path); if err != nil { panic(err) }; return strings.TrimSpace(string(b))
            }
            func main() {
                if len(os.Args) == 1 {
                    fmt.Println(file("/proof"))
                    if _, err := os.Stat("/child"); err == nil { fmt.Println(file("/child")) }
                    return
                }
                ns, err := os.Readlink("/proc/self/ns/net"); if err != nil { panic(err) }
                proof := strings.Join([]string{file("/revision"), file("/proc/sys/kernel/random/boot_id"),
                    file("/proc/sys/kernel/random/uuid"), ns}, " ")
                if err := os.WriteFile("/proof", []byte(proof), 0644); err != nil { panic(err) }
            }
            """#, directory: directory, context: context)
        let recipe = """
            FROM scratch
            COPY probe-arm64 /probe
            COPY revision /revision
            RUN ["/probe", "stamp"]
            LABEL \(owner)="\(project)"
            ENTRYPOINT ["/probe"]

            """
        try Data(recipe.utf8).write(to: URL(fileURLWithPath: context + "/Dockerfile"))
        try Data(project.utf8).write(to: URL(fileURLWithPath: context + "/revision"))
        try Data("linked-child".utf8).write(to: URL(fileURLWithPath: context + "/child"))
        try Data("FROM seed\nCOPY child /child\n".utf8).write(to: URL(fileURLWithPath: context + "/Child.Dockerfile"))
        _ = try await cli.checked(["start"] + gateway)
        gatewayStarted = true
        for (name, entitlements) in [(restricted, []), (allowed, ["network.host", "security.insecure"])] {
            let path = directory + "/" + (name == allowed ? "allow" : "deny") + ".sock"
            let transport = try await startNativeCachePeer(
                worker: name, owner: owner + "=" + project, image: pinnedBuilderImage, initImage: pinnedVminitImage,
                socket: path, apple: apple, runtime: runtime, daemonEntitlements: entitlements)
            transports.append(transport)
            _ = try await docker.checked(["buildx", "create", "--name", name, "--driver", "remote", "unix://" + path])
        }
        let bootID = ["cat", "/proc/sys/kernel/random/boot_id"]
        let allowedBoot = try await workerInfo(allowed, bootID)
        let restrictedBoot = try await workerInfo(restricted, bootID)
        try #require(UUID(uuidString: allowedBoot) != nil && allowedBoot != restrictedBoot)
        let allowedNet = try await workerInfo(allowed, ["readlink", "/proc/self/ns/net"])
        // This ordinary build cannot need an entitlement. Prove the negative-control worker is healthy.
        try checkout(requestHostNetwork: false, privileged: true)
        try await build("base", environmentBuilder: restricted)
        let control = try await loadedProof(baseTag)
        try #require(control[1] == restrictedBoot)
        try await build("child", environmentBuilder: allowed, flag: restricted, denies: "security.insecure")
        try checkout(requestHostNetwork: false)
        try await build("child", environmentBuilder: restricted, denies: "security.insecure")
        try #require(!(try await runtime.imageReferenceNames()).contains(childTag))

        try checkout(requestHostNetwork: true)
        try await build("base", environmentBuilder: restricted, denies: "network.host")
        try #require(try await loadedProof(baseTag) == control, "Failed build changed the previous loaded tag")
        try await build("base", environmentBuilder: restricted, flag: allowed)
        let direct = try await loadedProof(baseTag)
        try #require(direct[1] == allowedBoot && direct[2] != control[2] && direct[3] == allowedNet)
        try await build("child", environmentBuilder: allowed)
        let linked = try await loadedProof(childTag)
        try #require(linked == direct, "Linked Bake target did not reuse the selected worker's exact cached RUN")
        print("compose-builder-direct boot=\(direct[1]) cached-run=\(direct[2]) net=\(direct[3])")
        print("compose-builder-bake boot=\(linked[1]) cached-run=\(linked[2]) control-boot=\(control[1])")
    } catch {
        do { try await cleanup() } catch { Issue.record("Compose builder selection cleanup failed: \(error)") }
        print("Retained Compose builder selection fixture at " + directory)
        throw error
    }
    try await cleanup()
    try FileManager.default.removeItem(atPath: directory)
    print("compose-builder-selection-ok restored \(baseline.images.count) image references and native inventory")
}
