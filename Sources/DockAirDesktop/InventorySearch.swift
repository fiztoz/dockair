import Observation
import SwiftUI

/// Carries Edit → Find… to the visible search field. DockAir has one main window. A focused scene value left the
/// menu item disabled while another text field in the active window was being edited, so Cmd-F did nothing.
@MainActor @Observable final class InventorySearchRequest {
    private(set) var count = 0
    func send() { count += 1 }
}

struct InventorySearchCommands: Commands {
    let request: InventorySearchRequest

    var body: some Commands {
        CommandGroup(after: .textEditing) {
            Button("Find…") { request.send() }
                .keyboardShortcut("f", modifiers: .command)
        }
    }
}

private struct InventorySearch: ViewModifier {
    @Binding var text: String
    let prompt: LocalizedStringKey
    let available: Bool
    @Environment(InventorySearchRequest.self) private var request
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .searchable(text: $text, prompt: prompt)
            .searchFocused($focused)
            .onChange(of: request.count) { if available { focused = true } }
    }
}

extension View {
    func inventorySearch(text: Binding<String>, prompt: LocalizedStringKey, available: Bool = true) -> some View {
        modifier(InventorySearch(text: text, prompt: prompt, available: available))
    }
}
