import SwiftUI
import KeySpendKit

/// The whole app lives in this one panel: usage, the API list, and the editor
/// are routes within it rather than separate windows.
///
/// A separate settings window is the wrong shape for an accessory app — with
/// no Dock icon, a window that loses focus is hard to get back, and
/// `openSettings()` from a MenuBarExtra is unreliable for exactly that reason.
struct PanelView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch model.route {
            case .usage where !model.hasProviders:
                // First run: straight to the form, since a key is the only
                // thing the app needs before it can show anything.
                ProviderEditor(model: model, target: .new, isFirstRun: true)
            case .usage:
                usage
            case .apiList:
                APIListView(model: model)
            case .editor(.existing(let provider)) where provider.adapter.isSubscription:
                SubscriptionDetails(model: model, provider: provider)
            case .editor(let target):
                ProviderEditor(model: model, target: target)
            }
        }
        .animation(.easeInOut(duration: 0.16), value: model.route)
        // MenuBarExtra keeps this view alive between opens, so `.task` fires
        // only once. The panel window becoming key marks every open. The
        // cached numbers stay on screen while the refresh runs.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.refreshAfterPanelAppears()
        }
        // Closing the panel returns it to the home screen for the next open.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            model.panelDidClose()
        }
    }

    // MARK: - Usage route

    private var usage: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelHeader(title: "KeySpend", showsMark: true) {
                Button {
                    model.go(.editor(.new))
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .disabled(!model.settings.canAddMore)
                .help("Add key")

                Button {
                    Task { await model.refreshAll(force: true) }
                } label: {
                    // System symbol effect: spins while refreshing and stops
                    // cleanly, without the backwards spin of a manual
                    // rotation animation being undone.
                    Image(systemName: "arrow.clockwise")
                        .symbolEffect(.rotate, options: .repeat(.continuous),
                                      isActive: model.coordinator.isRefreshing)
                }
                .buttonStyle(.borderless)
                .disabled(model.coordinator.isRefreshing)
                .help("Refresh all")
            }

            if model.coordinator.needsKeychainAccess {
                Divider()
                KeychainBanner {
                    Task { await model.refreshAll(force: true) }
                }
            }

            if let update = model.availableUpdate {
                Divider()
                UpdateBanner(update: update)
            }

            Divider()
            VStack(spacing: 1) {
                ForEach(model.providers) { provider in
                    ProviderRow(
                        provider: provider,
                        title: model.coordinator.title(for: provider),
                        state: model.coordinator.state(for: provider),
                        onOpen: { model.go(.editor(.existing(provider))) }
                    )
                }
            }
            .padding(6)

            Divider()
            footer
        }
    }

    /// When the last refresh finished; before the first one, the newest
    /// saved reading. A key that failed shows its own warning instead of
    /// dragging this time back.
    private var lastUpdated: Date? {
        model.coordinator.lastRefreshed
            ?? model.providers.compactMap { model.coordinator.state(for: $0).lastReading?.fetchedAt }.max()
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                model.go(.apiList)
            } label: {
                Label("Settings", systemImage: "gearshape")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)

            Spacer()

            if let updated = lastUpdated {
                // Ticks on its own while the panel is open, so "just now"
                // doesn't linger for minutes between refreshes.
                TimelineView(.periodic(from: .now, by: 15)) { context in
                    Text("Updated \(Formatting.age(since: updated, now: context.date))")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer()

            Button("Quit") { NSApplication.shared.terminate(nil) }
                .buttonStyle(.borderless)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

/// Shared header so every route lines up to the same grid.
struct PanelHeader<Trailing: View>: View {
    let title: String
    var showsMark = false
    var onBack: (() -> Void)?
    /// Shown between the title and the trailing buttons, centred in the gap.
    var center: AnyView?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 7) {
            if let onBack {
                // The arrow alone is a tiny target; the whole "‹ Title" area
                // goes back.
                Button(action: onBack) {
                    HStack(spacing: 7) {
                        Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                        Text(title).font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                    }
                    .padding(.vertical, 4)
                    .padding(.trailing, 8)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Back")
            } else {
                if showsMark {
                    Image(nsImage: AppMark.image(height: 14)).accessibilityHidden(true)
                }
                Text(title).font(.system(size: 13, weight: .semibold))
            }
            Spacer(minLength: 6)
            if let center {
                center
                Spacer(minLength: 6)
            }
            trailing
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 9)
    }
}

/// One quiet line when a newer release exists. Updating stays in Homebrew;
/// the app only tells you and hands you the command.
struct UpdateBanner: View {
    let update: UpdateInfo
    @State private var copied = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(.tint)
            Text("Version \(update.version) available")
                .font(.system(size: 11, weight: .medium))
            Spacer()
            Button(copied ? "Copied" : "Copy update command") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(UpdateCheck.brewCommand, forType: .string)
                copied = true
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11))
            .help(UpdateCheck.brewCommand)
            if let url = update.url {
                Link("Download", destination: url)
                    .font(.system(size: 11))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }
}

/// Shown once (not per row) when Keychain access was refused. "Allow" asks
/// macOS again; choosing "Always Allow" there stops future prompts for this
/// version of the app.
struct KeychainBanner: View {
    let allow: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "key.fill").foregroundStyle(.orange)
            Text("KeySpend needs Keychain access to read your keys.")
                .font(.system(size: 11))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Allow", action: allow)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
