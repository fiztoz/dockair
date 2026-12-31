import Testing

@testable import DockAirDesktop

@Test func desktopNamespaceRemovalRequiresExplicitReselection() {
    var scope = NamespaceSelection()
    scope.update(["default", "team"])
    #expect(scope.selected == "default")
    scope.selected = "team"
    scope.update(["team", "default"])
    #expect(scope.selected == "team")
    scope.update(["default"])
    #expect(scope.selected == nil && scope.choices == ["default"])
    scope.update(["default", "team"])
    #expect(scope.selected == nil)
    scope.selected = "team"
    scope.update([])
    #expect(scope.selected == nil && scope.choices.isEmpty)
}
