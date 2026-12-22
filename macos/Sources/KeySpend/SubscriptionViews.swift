import SwiftUI
import KeySpendKit

/// Settings → Subscriptions: one switch per plan. There is nothing to fill
/// in: the limits come from the tool the user is already signed in to.
struct SubscriptionsSection: View {
    @Bindable var model: AppModel
    @State private var otherProfiles: [String] = []
    @State private var copied = false

    /// Found on this Mac, plus any already tracked whose folder has gone.
    private var claudeProfiles: [String] {
        let tracked = model.providers.filter { $0.adapter == .claude }.compactMap(\.profile)
        return Set(otherProfiles).union(tracked).sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Subscriptions")
                .font(.system(size: 11, weight: .semibold))
            ForEach(AdapterKind.subscriptions, id: \.self) { kind in
                row(kind, profile: nil)
                if kind == .claude {
                    ForEach(claudeProfiles, id: \.self) { row(kind, profile: $0) }
                }
            }
            Text("Shows your plan's limits using Claude Code or Codex on this Mac. Your sign-in is never read.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Text("Another Claude account? Sign in from Terminal:")
                    .foregroundStyle(.secondary)
                Button(copied ? "Copied" : "Copy command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(ClaudeSubscription.addAccountCommand, forType: .string)
                    copied = true
                }
                .buttonStyle(.borderless)
                .help(ClaudeSubscription.addAccountCommand)
            }
            .font(.system(size: 10))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { findProfiles() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in findProfiles() }
    }

    private func findProfiles() {
        otherProfiles = ClaudeSubscription.otherProfiles()
        copied = false
    }

    private func row(_ kind: AdapterKind, profile: String?) -> some View {
        let provider = model.settings.subscription(kind, profile: profile)
        let state = provider.map { model.coordinator.state(for: $0) }
        let account = state?.lastReading?.account ?? profile.map { "~/\($0)" }
        return HStack(spacing: 8) {
            Text(kind.label).font(.system(size: 12))
            if let account {
                Text(account).font(.system(size: 10)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 4)
            if let state { status(state) }
            Toggle([kind.label, account].compactMap(\.self).joined(separator: " "), isOn: Binding(
                get: { model.settings.subscription(kind, profile: profile) != nil },
                set: { model.setSubscription(kind, profile: profile, isOn: $0) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
        }
    }

    @ViewBuilder
    private func status(_ state: ProviderState) -> some View {
        switch state {
        case .failed(let error, _):
            Text(error.shortMessage).font(.system(size: 10)).foregroundStyle(.orange).lineLimit(1)
        case .idle, .refreshing(previous: .none):
            ProgressView().controlSize(.mini)
        default:
            EmptyView()
        }
    }
}

/// A subscription's own screen: every limit the plan reports.
struct SubscriptionDetails: View {
    @Bindable var model: AppModel
    let provider: Provider

    private var state: ProviderState { model.coordinator.state(for: provider) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelHeader(title: provider.displayName, onBack: { model.go(model.editorOrigin) }) {
                Button("Stop tracking") {
                    model.setSubscription(provider.adapter, profile: provider.profile, isOn: false)
                    model.go(model.hasProviders ? model.editorOrigin : .usage)
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11))
            }
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                if let account = state.lastReading?.account {
                    note("Account: \(account)")
                } else if let profile = provider.profile {
                    note("Sign-in: ~/\(profile)")
                }
                if let reading = state.lastReading {
                    ForEach(reading.constraints) { window in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text("\(window.windowName) limit").font(.system(size: 12, weight: .medium))
                                Spacer()
                                Text("\(Formatting.percentUsed(window)) used")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            GaugeBar(fraction: window.fractionUsed ?? 0, blocked: window.isExhausted)
                            note(window.resetsAt == nil ? "Reset time not reported"
                                 : Formatting.resetDescription(window.resetsAt))
                        }
                    }
                    TimelineView(.periodic(from: .now, by: 15)) { context in
                        note("Updated \(Formatting.age(since: reading.fetchedAt, now: context.date))")
                    }
                } else if case .failed = state {
                    EmptyView()
                } else {
                    note("Checking your limits…")
                }
                if case .failed(let error, _) = state {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Image(systemName: "exclamationmark.circle").font(.system(size: 9))
                        Text(error.displayMessage)
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 10)).foregroundStyle(.secondary)
    }
}
