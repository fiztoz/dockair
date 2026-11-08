import Foundation
import Testing

@testable import DockAirCore

/// Exercises the native prune primitives without pruning the shared store:
/// a gateway prune selects whole digests and could untag the user's images.
/// Garbage collection only removes content no image references.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_RUNTIME"] != nil))
func nativeImagePrunePrimitivesUntagOneExactReference() async throws {
    let runtime = try await NativeRuntime()
    try await ensureNativeImage(runtime, "alpine:3.22", platform: "")
    let reference = "docker.io/dockair-test/prune-" + newID().prefix(12) + ":1"
    try await runtime.tag("alpine:3.22", target: reference)
    var untagged = false
    defer {
        if !untagged { Task { try? await runtime.untagImage(reference) } }
    }
    let infrastructure = try await runtime.infrastructureImages()
    // Stock and DockAir-patched init images both end in "vminit".
    #expect(infrastructure.contains { imageRepository($0).hasSuffix("vminit") })
    let before = try await runtime.images().map(imageStoreReference)
    try #require(before.contains(reference))
    try await runtime.untagImage(reference)
    untagged = true
    let after = try await runtime.images().map(imageStoreReference)
    #expect(!after.contains(reference))
    #expect(after.contains { $0.hasSuffix("alpine:3.22") })
    #expect(try await runtime.collectImageGarbage() >= 0)
    // Shared content is still referenced by alpine:3.22.
    _ = try await runtime.image("alpine:3.22")
}
