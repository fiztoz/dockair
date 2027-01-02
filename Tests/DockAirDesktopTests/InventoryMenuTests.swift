import AppKit
import Foundation
import SwiftUI
import Testing

@testable import DockAirDesktop

/// Exercise the real menu action without a window, a polling task or a Docker connection.
/// NSHostingMenu doesn't test whether macOS displays the app's menu-bar extra.
@MainActor @Test func desktopMenuRefreshUpdatesIdleInventory() async throws {
    actor Inventory {
        var requests: [[String]] = []

        func list(_ args: [String]) -> Data {
            requests.append(args)
            guard requests.count > 1 else { return Data() }
            let id = String(repeating: "a", count: 64)
            return Data(
                """
                {"ID":"\(id)","Names":"web","Image":"local:dev","State":"running","Status":"Up"}
                """.utf8)
        }
    }
    let inventory = Inventory()
    let fleet = Fleet { await inventory.list($0) }
    await fleet.refresh()
    let initial = try #require(fleet.checkedAt)
    // NSMenu dispatches through NSApp, which is nil in a standalone Swift Testing process.
    _ = NSApplication.shared
    let menu = NSHostingMenu(rootView: InventoryMenu(fleet: fleet))
    menu.update()
    try #require(menu.item(withTitle: "0 of 0 running") != nil)
    let refresh = try #require(menu.item(withTitle: "Refresh"))
    try #require(refresh.isEnabled)
    menu.performActionForItem(at: menu.index(of: refresh))
    for _ in 0..<100 where fleet.checkedAt == initial {
        try await Task.sleep(for: .milliseconds(10))
    }
    let current = try #require(fleet.checkedAt)
    #expect(current > initial)
    let request = ["ps", "--all", "--no-trunc", "--format", "json"]
    #expect(await inventory.requests == [request, request])
    menu.update()
    #expect(menu.item(withTitle: "1 of 1 running") != nil)
    let checked = "Checked \(current.formatted(date: .abbreviated, time: .standard))"
    #expect(menu.item(withTitle: checked) != nil)
}
