import Foundation
import Testing

@testable import DockAirCore

/// Cached source only. No registry, container lifecycle, or store-wide garbage collection.
@Test(.enabled(if: ProcessInfo.processInfo.environment["DOCKAIR_TEST_IMAGE_TAG_EVENTS"] == "1"))
func nativeTagEventUsesReturnedDescriptor() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let runtime = try await NativeRuntime()
    let gateway = Gateway(store: try Store(directory: directory), runtime: runtime)
    let source = "docker.io/library/alpine:3.22"
    let repo = "dockair.invalid/event-test-" + newID()
    let target = repo + ":one"
    let expected = try await runtime.image(source)["configuration"]["descriptor"]["digest"].string
    try #require(expected.hasPrefix("sha256:") && expected.count == 71)
    try #require(try await !runtime.images().contains { imageStoreReference($0) == target })
    func removeOwnedTag() async throws {
        guard let row = try await runtime.images().first(where: { imageStoreReference($0) == target }) else { return }
        guard row["configuration"]["descriptor"]["digest"].string == expected else {
            throw APIError(409, "refusing to untag changed test reference: \(target)")
        }
        try await runtime.untagImage(target)
    }
    do {
        let response = await gateway.handle(
            try Request(method: "POST", uri: "/v1.45/images/\(source)/tag?repo=\(repo)&tag=one"))
        try #require(response.status == 201, "\(String(decoding: response.body, as: UTF8.self))")
        let actual = try await runtime.image(target)["configuration"]["descriptor"]["digest"].string
        #expect(actual == expected)
        let tags = await gateway.eventHistory.events.filter { $0["Type"] == "image" && $0["Action"] == "tag" }
        #expect(tags.map { $0["Actor"]["ID"].string } == [actual])
        #expect(tags.map { $0["Actor"]["Attributes"]["name"].string } == [target])
    } catch {
        try await removeOwnedTag()
        throw error
    }
    try await removeOwnedTag()
    #expect(try await !runtime.images().contains { imageStoreReference($0) == target })
}
