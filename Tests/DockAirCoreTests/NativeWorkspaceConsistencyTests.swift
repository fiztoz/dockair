import CryptoKit
import Foundation
import Testing

@testable import DockAirCore

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_WORKSPACE_CONSISTENCY"] == "1"))
func nativeDevContainersWorkspaceConsistency() async throws {
    try await verifyDevContainerWorkspace(
        script: "verify-workspace-consistency.mjs", image: "alpine:3.22",
        label: "test.dockair.workspace-consistency", marker: "devcontainers-workspace-consistency-ok")
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_WORKSPACE_BINDS"] == "1"))
func nativeDevContainersWorkspaceAndFileBinds() async throws {
    try #require(ProcessInfo.processInfo.environment["DOCKAIR_INIT_IMAGE"] == nil, "Use stock Apple guests")
    try await verifyDevContainerWorkspace(
        script: "verify-workspace-consistency.mjs", image: "alpine:3.22",
        label: "test.dockair.workspace-consistency", marker: "devcontainers-workspace-and-file-ok",
        arguments: ["--workspace-and-file"])
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_VOLUME_WORKSPACE"] == "1"))
func nativeDevContainersVolumeWorkspace() async throws {
    try await verifyDevContainerWorkspace(
        script: "verify-volume-workspace.mjs", image: "mcr.microsoft.com/devcontainers/base:alpine3.22",
        label: "test.dockair.volume-workspace", marker: "devcontainers-volume-workspace-ok")
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DEVCONTAINERS_PROFILE"] == "1"))
func nativeDevContainersDefaultShellProbe() async throws {
    try await verifyDevContainerWorkspace(
        script: "verify-shell-probe.mjs", image: "node:22-alpine",
        label: "test.dockair.shell-probe", marker: "devcontainers-default-shell-probe-ok")
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DEVCONTAINERS_FEATURE_ORDER"] == "1"))
func nativeDevContainersFeatureInstallOrder() async throws {
    try await verifyDevContainerWorkspace(
        script: "verify-feature-order.mjs", image: "mcr.microsoft.com/devcontainers/base:alpine3.22",
        label: "test.dockair.feature-order", marker: "devcontainers-feature-order-ok", build: .dockerfile)
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DEVCONTAINERS_TRANSITIVE_FEATURES"] == "1"))
func nativeDevContainersTransitiveOCIFeatures() async throws {
    try await verifyDevContainerWorkspace(
        script: "verify-feature-order.mjs", image: "mcr.microsoft.com/devcontainers/base:alpine3.22",
        label: "test.dockair.transitive-features", marker: "devcontainers-transitive-features-ok", build: .dockerfile,
        timeout: .seconds(360), arguments: ["--transitive-oci"])
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_EDITOR_TRANSITIVE_FEATURES"] == "1"))
func nativeDevContainersEditorTransitiveOCIFeatures() async throws {
    try #require(ProcessInfo.processInfo.environment["DOCKAIR_INIT_IMAGE"] == nil, "Use stock Apple guests")
    try await verifyDevContainerWorkspace(
        script: "verify-feature-order.mjs", image: "mcr.microsoft.com/devcontainers/base:alpine3.22",
        label: "test.dockair.transitive-features", marker: "devcontainers-editor-transitive-features-ok",
        build: .dockerfile, timeout: .seconds(800), arguments: ["--editor-transitive-oci"])
}

@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DEVCONTAINERS_OUTSIDE_DOCKER"] == "1"))
func nativeDevContainersOutsideDocker() async throws {
    try #require(ProcessInfo.processInfo.environment["DOCKAIR_INIT_IMAGE"] == nil, "Use stock Apple guests")
    try await verifyDevContainerWorkspace(
        script: "verify-outside-docker.mjs", image: "swift:6.3-noble", label: "test.dockair.outside-docker",
        marker: "devcontainers-outside-docker-ok", build: .imageWithFeatures, additionalImages: ["alpine:3.22"],
        timeout: .seconds(900))
}

/// Every devcontainer.json property group in one run: an image config, lifecycle hooks, a
/// Dockerfile config with a Feature, a Compose config and an amd64-only image.
@Test(
    .enabled(
        if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
            && ProcessInfo.processInfo.environment["DOCKAIR_TEST_DEVCONTAINERS_PROPERTIES"] == "1"
            && (try? executablePath("docker-compose")) != nil))
func nativeDevContainersPropertyMatrix() async throws {
    try #require(ProcessInfo.processInfo.environment["DOCKAIR_INIT_IMAGE"] == nil, "Use stock Apple guests")
    try await verifyDevContainerWorkspace(
        script: "verify-properties.mjs", image: "mcr.microsoft.com/devcontainers/base:alpine3.22",
        label: "test.dockair.properties", marker: "devcontainers-property-matrix-ok", build: .dockerfile,
        additionalImages: ["alpine:3.22"], timeout: .seconds(1800))
}

private enum DevContainerBuild: String {
    case dockerfile = ""
    case imageWithFeatures = "-features"

    /// Dev Containers CLI 0.89.0 hashes the workspace path passed to the CLI. Its image-based
    /// Feature build appends "-features" to that name, while a Dockerfile build uses it directly.
    func tag(workspace: String) -> String {
        let hash = SHA256.hash(data: Data(workspace.utf8)).map { String(format: "%02x", $0) }.joined()
        return "vsc-" + (workspace as NSString).lastPathComponent + "-" + hash + rawValue
    }
}

private func verifyDevContainerWorkspace(
    script: String, image: String, label: String, marker: String, build: DevContainerBuild? = nil,
    additionalImages: [String] = [], timeout: Duration = .seconds(240), arguments: [String] = []
) async throws {
    let work = try temporaryDirectory()
    let runtime = try await NativeRuntime()
    for cached in [image] + additionalImages { _ = try await runtime.image(cached) }
    let before = try await capturePhase2Profile(runtime)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let cli =
        ProcessInfo.processInfo.environment["DOCKAIR_TEST_BINARY"] ?? root.appendingPathComponent("bin/dockair").path
    var environment = ProcessInfo.processInfo.environment
    var buildReference: String?
    if let build {
        try #require(
            ["stopped", "running"].contains(before.containers["buildkit"] ?? ""), "Configure the Apple builder")
        let tag = build.tag(workspace: work + "/workspace")
        let key = try runtime.normalizeImageReference(tag + ":latest")
        try #require(!before.images.contains { $0.hasPrefix(key + "|") })
        buildReference = key
        environment["DOCKAIR_TEST_BUILD_TAG"] = tag
        _ = try await ProcessRunner(binary: "/usr/bin/codesign").checked(["--verify", "--strict", cli])
        environment["DOCKAIR_TEST_BUILDX_PATH"] = try executablePath("docker-buildx")
        environment["DOCKAIR_TEST_COMPOSE_PATH"] = try? executablePath("docker-compose")
    }
    let runner = ProcessRunner(binary: try executablePath("node"), environment: environment)
    func restoreBuild() async throws {
        guard let buildReference else { return }
        if try await runtime.images().contains(where: { $0["buildReference"].string == buildReference }) {
            try await runtime.untagImage(buildReference)
        }
        if before.containers["buildkit"] == "stopped",
            containerState(try await runtime.container("buildkit")) == "running"
        {
            try await runtime.stop("buildkit", seconds: 10, signal: nil)
        }
    }
    do {
        let result = try await runner.run(
            [root.appendingPathComponent("examples/devcontainers/" + script).path, work, cli] + arguments,
            timeout: timeout)
        let output = String(decoding: result.stdout + result.stderr, as: UTF8.self)
        print(output)
        try #require(result.code == 0 && output.contains(marker), "Retained \(work)")
        try await restoreBuild()
        try #require(try await capturePhase2Profile(runtime) == before, "Native inventory changed. Retained \(work)")
    } catch {
        // The outer deadline can interrupt Node before its private gateway teardown completes.
        let daemon = ProcessRunner(binary: cli, environment: ProcessInfo.processInfo.environment)
        let stopped = try? await daemon.run(["stop", "--data-dir", work + "/state", "--socket", work + "/docker.sock"])
        if stopped?.code == 0, let state = try? Store(directory: work + "/state") {
            for record in state.snapshot().containers.values
            where !record.config["Labels"][label].string.isEmpty {
                try? await runtime.delete(record.runtimeName, force: true)
            }
        }
        do { try await restoreBuild() } catch { Issue.record("Failed to clean up the test build: \(error)") }
        #expect(
            try await capturePhase2Profile(runtime) == before, "Failed to restore native inventory. Retained \(work)")
        throw error
    }
    try FileManager.default.removeItem(atPath: work)
}
