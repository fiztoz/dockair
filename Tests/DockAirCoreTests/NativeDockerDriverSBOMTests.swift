import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DOCKER_DRIVER_SBOM"] == "1"))
func nativeDockerDriverLoadsScannerSBOMForBothPlatforms() async throws {
    try await verifyLoadedScannerSBOM(usingCompose: false)
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_COMPOSE_BUILD_ATTESTATIONS"] == "1"))
func nativeDockAirComposeBuildAttestsBothPlatforms() async throws {
    try await verifyLoadedScannerSBOM(usingCompose: true)
}

private func verifyLoadedScannerSBOM(usingCompose: Bool) async throws {
    let runtime = try await NativeRuntime()
    let baseline = try await capturePhase2Profile(runtime)
    let initial = try #require(baseline.containers["buildkit"], "Configure the managed Apple builder first")
    try #require(["running", "stopped"].contains(initial))
    let configuration = try await runtime.container("buildkit")["configuration"]
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let binary =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", binary])
    let token = String(newID().prefix(16))
    let tag = "dockair.invalid/sbom-\(token):proof"
    try #require(!baseline.images.contains { $0.hasPrefix(tag + "|") })
    let directory = try temporaryDirectory()
    let socket = directory + "/docker.sock"
    let context = directory + "/context"
    let archive = directory + "/saved.tar"
    for arch in ["arm64", "amd64"] {
        let name = "dockair-sbom-\(token)-\(arch)"
        let installed = context + "/\(arch)/app/node_modules/" + name
        try privateDirectory(installed)
        let package: JSON = ["name": .string(name), "version": "1.2.3", "license": "MIT"]
        try package.data().write(to: URL(fileURLWithPath: installed + "/package.json"))
    }
    let dockerfile = """
        FROM scratch
        ARG TARGETARCH
        COPY ${TARGETARCH}/ /
        LABEL test.dockair.sbom="\(token)"

        """
    try Data(dockerfile.utf8).write(to: URL(fileURLWithPath: context + "/Dockerfile"))
    let docker = try isolatedBuildxClient(directory: directory, socket: socket)
    // An explicit, unrelated empty auth entry keeps Docker from autodetecting the user's Keychain.
    try Data(#"{"auths":{"dockair.invalid":{}}}"#.utf8)
        .write(to: URL(fileURLWithPath: directory + "/docker-config/config.json"))
    var environment = (docker.environment ?? [:]).filter {
        !$0.key.hasPrefix("DOCKAIR_") && !$0.key.hasPrefix("COMPOSE_")
    }
    environment["DOCKAIR_DEFAULT_NETWORK_ANCHOR"] = "0"
    environment["BUILDKIT_PROGRESS"] = "plain"
    let composeFile = directory + "/compose.yaml"
    if usingCompose {
        let yaml = """
            services:
              app:
                image: \(tag)
                network_mode: none
                build:
                  context: ./context
                  network: none
                  platforms: [linux/arm64, linux/amd64]
                  sbom: true
                  provenance: mode=max
              unselected:
                build:
                  context: ./context
                  dockerfile: Dockerfile.absent

            """
        try Data(yaml.utf8).write(to: URL(fileURLWithPath: composeFile))
        try FileManager.default.createSymbolicLink(
            atPath: directory + "/docker-config/cli-plugins/docker-compose",
            withDestinationPath: try executablePath("docker-compose"))
    }
    let cli = ProcessRunner(binary: binary, environment: environment)
    let endpoint = ["--socket", socket, "--data-dir", directory + "/state"]
    func cleanup() async throws {
        var failures: [String] = []
        if FileManager.default.fileExists(atPath: socket) {
            do { _ = try await cli.checked(["stop"] + endpoint) } catch {
                failures.append("stop private gateway: \(error)")
            }
        }
        do {
            for row in try await runtime.images() {
                let key = row["buildReference"].string
                let digest = row["configuration"]["descriptor"]["digest"].string
                guard key == tag || key == "untagged@" + digest,
                    !baseline.images.contains(try phase2ImageIdentity(image: row)),
                    imageVariant(row)?["config"]["config"]["Labels"]["test.dockair.sbom"].string == token
                else { continue }
                try await runtime.untagImage(key)
            }
        } catch { failures.append("remove fixture image: \(error)") }
        if initial == "stopped", containerState(try await runtime.container("buildkit")) == "running" {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
        try #require(try await runtime.container("buildkit")["configuration"] == configuration)
        try #require(
            try await capturePhase2Profile(runtime) == baseline && failures.isEmpty, "\(directory): \(failures)")
        print(
            "SBOM inventory restored: builder \(initial), \(baseline.containers.count) containers, "
                + "\(baseline.networks.count) networks, \(baseline.volumes.count) volumes, \(baseline.images.count) image references"
        )
    }
    do {
        _ = try await cli.checked(["start"] + endpoint)
        let info = try await docker.checked(["buildx", "inspect", "--bootstrap"], timeout: .seconds(90))
        let lines = String(decoding: info, as: UTF8.self).split(separator: "\n").map {
            $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        try #require(lines.contains("Driver: docker"))
        let build: CommandResult
        if usingCompose {
            build = try await cli.run(
                ["compose", "--socket", socket, "-p", "attest-" + token, "-f", composeFile, "build", "app"],
                timeout: .seconds(600))
        } else {
            build = try await docker.run(
                [
                    "buildx", "build", "--platform=linux/arm64,linux/amd64", "--network=none", "--progress=plain",
                    "--load", "--sbom=true", "--provenance=true", "--iidfile", directory + "/iid", "-t", tag, context,
                ], timeout: .seconds(600))
        }
        let transcript = build.stdout + build.stderr
        try transcript.write(to: URL(fileURLWithPath: directory + "/build.log"))
        try #require(build.code == 0, "\(String(decoding: transcript.suffix(4096), as: UTF8.self))")
        let scanner = "docker/buildkit-syft-scanner:stable-1"
        let log = String(decoding: transcript, as: UTF8.self)
        try #require(log.contains(scanner), "BuildKit did not identify its default scanner")
        if let resolved = log.split(separator: "\n").first(where: { $0.contains(scanner + "@sha256:") }) {
            print(resolved)
        }
        let inspection = try await docker.checked(["image", "inspect", "--format", "{{.Id}}", tag])
        let digest = String(decoding: inspection, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !usingCompose {
            let iid = try String(contentsOfFile: directory + "/iid", encoding: .utf8)
            try #require(iid.trimmingCharacters(in: .whitespacesAndNewlines) == digest)
        }
        try #require(try await runtime.image(tag)["configuration"]["descriptor"]["digest"].string == digest)
        _ = try await docker.checked(["image", "save", "--output", archive, tag], timeout: .seconds(120))
        let proof = try await ProcessRunner(binary: try executablePath("python3"))
            .checked(
                [root.appendingPathComponent("scripts/verify-buildx-sbom.py").path, archive, digest, token]
                    + (usingCompose ? ["--max-provenance"] : []))
        print(String(decoding: proof, as: UTF8.self))
    } catch {
        do { try await cleanup() } catch { Issue.record("SBOM cleanup failed: \(error)") }
        print("SBOM diagnostics: " + directory)
        throw error
    }
    try await cleanup()
    try FileManager.default.removeItem(atPath: directory)
}
