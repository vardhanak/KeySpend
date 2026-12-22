import SwiftUI
import KeySpendKit

@main
struct KeySpendApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        // MenuBarExtra with .window gives a real panel (arbitrary SwiftUI,
        // Liquid Glass background) rather than a list of menu items.
        MenuBarExtra {
            PanelView(model: model)
                .frame(width: 340)
        } label: {
            MenuBarLabel()
        }
        .menuBarExtraStyle(.window)
    }
}

/// Dock icon and app-switcher entry are suppressed here rather than only via
/// LSUIElement, so a `swift run` build behaves like the bundled app.
@MainActor
func configureAsAccessoryApp() {
    NSApplication.shared.setActivationPolicy(.accessory)
}
