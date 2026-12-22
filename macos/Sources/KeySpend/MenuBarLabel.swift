import SwiftUI

/// The menu bar icon: always half full, like the app icon, so it is easy to
/// recognise. The numbers are in the panel.
struct MenuBarLabel: View {
    var body: some View {
        Image(nsImage: AppMark.image()).accessibilityLabel("KeySpend")
    }
}
