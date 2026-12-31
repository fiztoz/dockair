import Foundation
import Testing

@testable import DockAirDesktop

struct InventoryFixtureTests {
    @MainActor @Test func readOnlyFixtureSupportsDesktopInventory() async throws {
        let fm = FileManager.default
        // The fixture compares the literal socket argument to Bun's physical script directory.
        let root = URL(fileURLWithPath: "/private/tmp/dockair-desktop-fixture-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }

        let home = root.appendingPathComponent("home", isDirectory: true)
        let data = root.appendingPathComponent("data", isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: data, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("scripts/tests/fixtures/desktop-inventory.ts")
        let fixture = root.appendingPathComponent("desktop-inventory.ts")
        try fm.copyItem(at: source, to: fixture)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)

        let path = try #require(ProcessInfo.processInfo.environment["PATH"])
        let client = DesktopClient(environment: [
            "HOME": home.path,
            "TMPDIR": root.path,
            "PATH": path,
            "DOCKAIR_HOME": data.path,
            "DOCKAIR_DOCKER": fixture.path,
        ])

        let fleet = Fleet(request: client.run)
        await fleet.refresh()
        #expect(fleet.problem == nil)
        #expect(fleet.machines.map(\.name) == ["store-web-1", "store-cache-1"])
        #expect(InventorySummary.matching(fleet.machines, query: "redis").map(\.name) == ["store-cache-1"])

        let projects = try await fleet.projects()
        #expect(projects.map(\.name) == ["store"])
        #expect(projects.first?.services == ["cache", "web"])
        #expect(projects.first?.running == 1)

        let catalog = ResourceCatalog(request: client.run)
        let images = try await catalog.list(.image)
        let volumes = try await catalog.list(.volume)
        let networks = try await catalog.list(.network)
        #expect(images.map(\.name) == ["nginx:alpine"])
        #expect(volumes.map(\.name) == ["store-data"])
        #expect(networks.map(\.name) == ["store-network"])
    }
}
