import AppKit
import Foundation
import SwiftUI
import Testing

@testable import DockAirDesktop

private struct SearchHost: View {
    let request: InventorySearchRequest
    let available: Bool
    @State private var name = "web"
    @State private var query = ""

    var body: some View {
        NavigationSplitView {
            Text("Sidebar")
        } detail: {
            TextField("Name", text: $name)
                .inventorySearch(text: $query, prompt: "Search", available: available)
        }
        .environment(request)
    }
}

private func nameField(in view: NSView) -> NSTextField? {
    if let field = view as? NSTextField, !(field is NSSearchField), field.isEditable { return field }
    return view.subviews.lazy.compactMap { nameField(in: $0) }.first
}

/// Hosts the real search modifier in a window that is never shown. This covers the request reaching the search
/// field, not the menu item or delivery of Cmd-F. SwiftUI drops the name field's focus in a hidden window even
/// without a request, so an unavailable search can only be checked for not taking focus.
@MainActor @Test(arguments: [true, false])
func desktopFindFocusesSearchOnlyWhenAvailable(available: Bool) async throws {
    let request = InventorySearchRequest()
    let window = NSWindow(
        contentViewController: NSHostingController(rootView: SearchHost(request: request, available: available)))
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.setContentSize(NSSize(width: 900, height: 600))
    window.layoutIfNeeded()

    let field = try #require(window.contentView.flatMap { nameField(in: $0) })
    #expect(window.makeFirstResponder(field))
    func editing() -> NSTextField? { (window.firstResponder as? NSTextView)?.delegate as? NSTextField }
    try #require(editing() === field)

    request.send()
    for _ in 0..<(available ? 100 : 20) where !(editing() is NSSearchField) {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(editing() is NSSearchField == available)
    #expect(field.stringValue == "web")
}

/// ResourceBrowser is not hosted here: it builds its own Docker client, which would read the real gateway.
@MainActor @Test(arguments: [true, false])
func desktopFindWaitsForContainerFailureAlert(compose: Bool) async throws {
    let id = String(repeating: "a", count: 64)
    let row = #"{"ID":"\#(id)","Names":"web","Image":"local:dev","State":"running","Status":"Up"}"#
    let fleet = Fleet { arguments in arguments.contains("--filter") ? Data() : Data(row.utf8) }
    await fleet.refresh()
    try #require(fleet.machines.count == 1)
    let request = InventorySearchRequest()
    let view = NavigationSplitView {
        Text("Sidebar")
    } detail: {
        if compose { ComposeBrowser(fleet: fleet) { _ in } } else { InventoryDashboard(fleet: fleet) }
    }
    let window = NSWindow(contentViewController: NSHostingController(rootView: view.environment(request)))
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.setContentSize(NSSize(width: 900, height: 600))
    window.layoutIfNeeded()
    func searching() -> Bool { (window.firstResponder as? NSTextView)?.delegate is NSSearchField }

    fleet.actionError = "Container action failed"
    try await Task.sleep(for: .milliseconds(100))
    request.send()
    for _ in 0..<20 where !searching() { try await Task.sleep(for: .milliseconds(20)) }
    #expect(!searching())

    fleet.actionError = nil
    try await Task.sleep(for: .milliseconds(100))
    request.send()
    for _ in 0..<100 where !searching() { try await Task.sleep(for: .milliseconds(20)) }
    #expect(searching())
}
