import ContainerAPIClient
import Darwin
import Foundation
import Testing

@testable import DockAirCore

// Phase 2 profile bookends for `scripts/verify-phase2.sh`.
//
// The script creates one private profile root and runs each named native case in
// its own swift-test process. Preflight records the native inventories before
// the first case; postflight proves the sequential passes left every identity and
// state alone. Both tests are gated on an explicit stage so a broad `--filter
// native` run cannot execute them in an unordered process.
//
// Everything here is read-only against the runtime: cached images are resolved
// through `runtime.image` (a miss fails instead of pulling), and no resource is
// created, started, deleted or restored.

private struct Phase2Marker: Codable, Sendable {
    let kind: String
}

/// Written by the postflight, and only after the comparison came back clean. Its
/// presence is what lets the script delete the private root, so it must never be
/// created for a run that was merely skipped or only reported non-fatal checks.
private struct Phase2Receipt: Codable, Sendable {
    let kind: String
    let version: Int
    let result: String
}

/// Native identities and states; also the before/after guard of the Compose
/// example verifiers in `NativeComposeFixture.swift`.
struct Phase2ProfileSnapshot: Codable, Equatable, Sendable {
    let version: Int
    let containers: [String: String]
    let networks: [String]
    let volumes: [String]
    let images: [String]
}

private let phase2RootPath = ProcessInfo.processInfo.environment["DOCKAIR_PHASE2_ROOT"] ?? ""
private let phase2Stage = ProcessInfo.processInfo.environment["DOCKAIR_PHASE2_STAGE"] ?? ""
private let phase2Enabled =
    ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil
    && !phase2RootPath.isEmpty

/// Confirms the root is the private directory the script created: absolute,
/// non-symlink, mode 0700, owned by this process, and carrying the fixed marker.
private func phase2ProfileRoot() throws -> String {
    let environment = ProcessInfo.processInfo.environment
    guard let root = environment["DOCKAIR_PHASE2_ROOT"], !root.isEmpty else {
        throw APIError(500, "DOCKAIR_PHASE2_ROOT must name the phase 2 profile root")
    }
    guard root.hasPrefix("/"), !root.contains("/../") else {
        throw APIError(500, "DOCKAIR_PHASE2_ROOT must be an absolute, normalized path")
    }
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: root) else {
        throw APIError(500, "DOCKAIR_PHASE2_ROOT does not exist")
    }
    guard attributes[.type] as? FileAttributeType == .typeDirectory else {
        throw APIError(500, "DOCKAIR_PHASE2_ROOT must be a directory, not a symlink or file")
    }
    guard (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700 else {
        throw APIError(500, "DOCKAIR_PHASE2_ROOT must be private (0700)")
    }
    guard (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid() else {
        throw APIError(500, "DOCKAIR_PHASE2_ROOT must be owned by the current user")
    }
    let markerPath = root + "/marker.json"
    guard let markerData = FileManager.default.contents(atPath: markerPath),
        let marker = try? JSONDecoder().decode(Phase2Marker.self, from: markerData),
        marker.kind == "dockair-phase2-profile"
    else {
        throw APIError(500, "DOCKAIR_PHASE2_ROOT is missing its profile marker")
    }
    return root
}

/// Writes one meta file with `O_EXCL` and mode 0600. A stale, concurrent or
/// replayed pass must not be able to replace evidence it was measured against.
private func phase2WriteExclusive(_ data: Data, to path: String, label: String) throws {
    let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard descriptor >= 0 else {
        throw APIError(500, "cannot create the phase 2 \(label) without overwriting")
    }
    defer { close(descriptor) }
    try data.withUnsafeBytes { buffer in
        var offset = 0
        while offset < buffer.count {
            let written = write(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
            if written < 0 {
                if errno == EINTR { continue }
                throw APIError(500, "cannot write the phase 2 \(label)")
            }
            offset += written
        }
    }
}

/// Exact inventory identity for one native image entry.
///
/// `configuration.name` is a display name: Apple strips the default registry, so
/// two distinct store keys can render identically and a display name alone would
/// silently merge two rows. `buildReference` is the exact key the image store
/// uses and `configuration.descriptor.digest` pins the content, so entries that
/// only look alike stay distinguishable. Both parts are required; an entry
/// missing either one fails instead of collapsing into a shared identity.
func phase2ImageIdentity(image: JSON) throws -> String {
    let reference = image["buildReference"].string
    guard !reference.isEmpty else {
        throw APIError(500, "native image inventory entry has no buildReference (store key)")
    }
    let digest = image["configuration"]["descriptor"]["digest"].string
    guard !digest.isEmpty else {
        throw APIError(500, "native image inventory entry has no descriptor digest")
    }
    return reference + "|" + digest
}

/// Apple's CLI hides configured infrastructure images, so every reference and
/// descriptor digest comes from the SDK inventory instead. Only identities are
/// kept; no config, environment or user-facing reference is printed.
private func phase2NetworkIdentity(_ network: JSON) throws -> String {
    let id = network["id"].string
    guard !id.isEmpty else { throw APIError(500, "native network inventory returned an incomplete entry") }
    return id
}

@Test func phase2NetworkIdentityUsesNativeResourceID() throws {
    #expect(try phase2NetworkIdentity(["id": "native-id", "configuration": ["name": "display"]]) == "native-id")
    #expect(throws: APIError.self) { try phase2NetworkIdentity(["name": "not-a-resource-id"]) }
}

func capturePhase2Profile(_ runtime: NativeRuntime) async throws -> Phase2ProfileSnapshot {
    var containers: [String: String] = [:]
    for container in try await runtime.containers() {
        let id = container["configuration"]["id"].string
        let state = container["status"]["state"].string
        guard !id.isEmpty, !state.isEmpty else {
            throw APIError(500, "native container inventory returned an incomplete entry")
        }
        containers[id] = state
    }
    let networks = try await runtime.networks().map(phase2NetworkIdentity).sorted()
    let volumes = try await ClientVolume.list().map(\.name).sorted()
    // Store key plus digest, never the display name: two rows with the same
    // display name must stay two rows.
    let images = try await runtime.images().map(phase2ImageIdentity).sorted()
    return Phase2ProfileSnapshot(
        version: 1, containers: containers, networks: networks, volumes: volumes, images: images)
}

@Test(.enabled(if: phase2Enabled && phase2Stage == "preflight"))
func nativePhase2ProfilePreflight() async throws {
    let root = try phase2ProfileRoot()
    let baselinePath = root + "/baseline.json"
    guard !FileManager.default.fileExists(atPath: baselinePath) else {
        throw APIError(500, "phase 2 baseline already exists; the profile root is not fresh")
    }
    // NativeRuntime enforces the Apple Container 1.7 compatibility gate.
    let runtime = try await NativeRuntime()
    // Cached references only: a miss must fail here rather than download.
    var requiredImages = [
        "alpine:3.22", "python:3.12-alpine", "postgres:17.6-alpine", "redis:7.4.5-alpine", serviceDNSImage,
    ]
    if let selectedInit = ProcessInfo.processInfo.environment["DOCKAIR_INIT_IMAGE"] {
        requiredImages.append(selectedInit)
    }
    for reference in requiredImages {
        _ = try await runtime.image(reference)
    }
    for executable in ["docker", "docker-compose", "node"] {
        _ = try executablePath(executable)
    }
    let snapshot = try await capturePhase2Profile(runtime)
    // The script treats this file as proof that the preflight really recorded an
    // inventory, so it is the last thing this pass does.
    try phase2WriteExclusive(try JSONEncoder().encode(snapshot), to: baselinePath, label: "baseline")
    print(
        "phase2 profile preflight: \(snapshot.containers.count) containers, "
            + "\(snapshot.networks.count) networks, \(snapshot.volumes.count) volumes, "
            + "\(snapshot.images.count) images recorded")
}

@Test(.enabled(if: phase2Enabled && phase2Stage == "postflight"))
func nativePhase2ProfilePostflight() async throws {
    let root = try phase2ProfileRoot()
    let baselinePath = root + "/baseline.json"
    guard let data = FileManager.default.contents(atPath: baselinePath) else {
        throw APIError(500, "phase 2 baseline is missing")
    }
    let baseline = try JSONDecoder().decode(Phase2ProfileSnapshot.self, from: data)
    let runtime = try await NativeRuntime()
    let current = try await capturePhase2Profile(runtime)
    // Counts only: never echo native references, configs or environment values.
    var changes: [String] = []
    if current.containers != baseline.containers {
        let before = Set(baseline.containers.keys)
        let after = Set(current.containers.keys)
        let changed = before.intersection(after).filter { baseline.containers[$0] != current.containers[$0] }.count
        changes.append(
            "containers +\(after.subtracting(before).count) -\(before.subtracting(after).count) ~\(changed)")
    }
    let networkDelta = Set(current.networks).symmetricDifference(baseline.networks)
    if !networkDelta.isEmpty {
        let before = Set(baseline.networks)
        changes.append(
            "networks +\(Set(current.networks).subtracting(before).count) "
                + "-\(before.subtracting(current.networks).count)")
    }
    let volumeDelta = Set(current.volumes).symmetricDifference(baseline.volumes)
    if !volumeDelta.isEmpty {
        let before = Set(baseline.volumes)
        changes.append(
            "volumes +\(Set(current.volumes).subtracting(before).count) "
                + "-\(before.subtracting(current.volumes).count)")
    }
    let imageDelta = Set(current.images).symmetricDifference(baseline.images)
    if !imageDelta.isEmpty {
        let before = Set(baseline.images)
        changes.append(
            "images +\(Set(current.images).subtracting(before).count) "
                + "-\(before.subtracting(current.images).count)")
    }
    guard changes.isEmpty else {
        throw APIError(500, "phase 2 profile changed: " + changes.joined(separator: ", "))
    }
    // Reached only on a full match. `#expect` is never the gate here: without this
    // receipt the script refuses to accept the profile and keeps the root.
    let receipt = Phase2Receipt(kind: "dockair-phase2-profile-postflight", version: 1, result: "unchanged")
    try phase2WriteExclusive(try JSONEncoder().encode(receipt), to: root + "/postflight-receipt.json", label: "receipt")
    print(
        "phase2 profile postflight: \(current.containers.count) containers, "
            + "\(current.networks.count) networks, \(current.volumes.count) volumes, "
            + "\(current.images.count) images unchanged")
}

// Offline regressions for the inventory identity used above. No runtime, no
// native state and no network: the helper is pure over a JSON row.

private let phase2IdentityDigest = "sha256:" + String(repeating: "c", count: 64)

private func phase2IdentityImage(reference: String?, digest: String?, name: String) -> JSON {
    var descriptor: [String: JSON] = [:]
    if let digest { descriptor["digest"] = .string(digest) }
    var image: JSON = ["configuration": ["name": .string(name), "descriptor": .object(descriptor)]]
    if let reference { image["buildReference"] = .string(reference) }
    return image
}

@Test func phase2ImageIdentityKeepsDisplayNameCollisionsDistinct() throws {
    // Apple's display name drops the default registry, so these two rows read
    // `library/build:latest` and `build:latest`. Keyed by display name they would
    // merge and hide a real inventory change; the store key keeps them apart.
    let first = try phase2ImageIdentity(
        image: phase2IdentityImage(
            reference: "registry-1.docker.io/library/build:latest", digest: phase2IdentityDigest,
            name: "build:latest"))
    let second = try phase2ImageIdentity(
        image: phase2IdentityImage(
            reference: "registry-1.docker.io/acme/build:latest", digest: phase2IdentityDigest,
            name: "build:latest"))
    #expect(first != second)
    #expect(Set([first, second]).count == 2)
    // The snapshot comparison must see one added and one removed row, not none.
    #expect(Set([first]).symmetricDifference([second]).count == 2)
    #expect(first.hasPrefix("registry-1.docker.io/library/build:latest|" + phase2IdentityDigest))
    #expect(second.hasPrefix("registry-1.docker.io/acme/build:latest|" + phase2IdentityDigest))
}

@Test func phase2ImageIdentityRejectsIncompleteEntries() {
    let reference = "registry-1.docker.io/library/build:latest"
    #expect(throws: APIError.self) {
        _ = try phase2ImageIdentity(
            image: phase2IdentityImage(reference: nil, digest: phase2IdentityDigest, name: "build:latest"))
    }
    #expect(throws: APIError.self) {
        _ = try phase2ImageIdentity(
            image: phase2IdentityImage(reference: "", digest: phase2IdentityDigest, name: "build:latest"))
    }
    #expect(throws: APIError.self) {
        _ = try phase2ImageIdentity(
            image: phase2IdentityImage(reference: reference, digest: nil, name: "build:latest"))
    }
    #expect(throws: APIError.self) {
        _ = try phase2ImageIdentity(
            image: phase2IdentityImage(reference: reference, digest: "", name: "build:latest"))
    }
    // A display name is not a stand-in for the store key.
    #expect(throws: APIError.self) {
        _ = try phase2ImageIdentity(
            image: phase2IdentityImage(reference: nil, digest: phase2IdentityDigest, name: reference))
    }
}
