import SwiftUI
import KeySpendKit

/// Settings → Alerts: one set of thresholds for every key and subscription.
struct AlertsSection: View {
    @Bindable var model: AppModel
    @State private var isDenied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Alerts")
                .font(.system(size: 11, weight: .semibold))
            HStack(spacing: 14) {
                ForEach(model.settings.alerts.levels.indices, id: \.self) { index in
                    AlertLevelField(level: model.settings.alerts.levels[index]) { model.setAlert($0, at: index) }
                }
            }
            if model.providers.contains(where: { AdapterKind.keyed.contains($0.adapter) && $0.adapter != .litellm }) {
                LowBalanceField(value: model.settings.alerts.lowBalance) { model.setLowBalance($0) }
            }
            if model.providers.contains(where: { $0.adapter.isSubscription }) {
                Toggle("When a 5-hour limit resets", isOn: Binding(
                    get: { model.settings.alerts.fiveHourReset }, set: { model.setFiveHourReset($0) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
            }
            Text("Notifies you when a key has used this much of the budget it shows on the home screen, or a subscription this much of a limit.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if isDenied {
                HStack(spacing: 6) {
                    Text("Notifications are turned off for KeySpend.")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                    Button("Open System Settings") { Notifier.openSystemSettings() }
                        .buttonStyle(.borderless)
                        .font(.system(size: 10))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: model.settings.alerts) {
            isDenied = model.settings.alerts.isOn ? await model.notifier.isDenied() : false
        }
    }
}

/// "Balance below [5]", for services that report money left and no limit.
private struct LowBalanceField: View {
    let value: AlertSettings.LowBalance
    let onChange: (AlertSettings.LowBalance) -> Void
    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 4) {
            Toggle("Alert when the balance is low", isOn: Binding(
                get: { value.isOn }, set: { onChange(.init(amount: value.amount, isOn: $0)) }
            ))
            .labelsHidden()
            .toggleStyle(.checkbox)
            Text("Balance below").font(.system(size: 11))
            TextField("Amount", text: $text)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11).monospacedDigit())
                .multilineTextAlignment(.trailing)
                .frame(width: 56)
                .disabled(!value.isOn)
                .focused($isFocused)
                .onSubmit(commit)
                .onChange(of: isFocused) { _, focused in if !focused { commit() } }
            Text("in its own currency").font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .onAppear { text = shown(value.amount) }
        .onDisappear(perform: commit)
        .onChange(of: value) { _, new in text = shown(new.amount) }
    }

    private func shown(_ amount: Double) -> String { amount.formatted(.number.grouping(.never)) }

    private func commit() {
        let typed = try? Double(text.trimmingCharacters(in: .whitespaces), format: .number)
        let new = AlertSettings.LowBalance(amount: typed ?? value.amount, isOn: value.isOn)
        text = shown(new.amount)
        if new != value { onChange(new) }
    }
}

private struct AlertLevelField: View {
    let level: AlertLevel
    let onChange: (AlertLevel) -> Void
    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 4) {
            Toggle("Alert at \(level.percent)% used", isOn: Binding(
                get: { level.isOn },
                set: { onChange(AlertLevel(percent: level.percent, isOn: $0)) }
            ))
            .labelsHidden()
            .toggleStyle(.checkbox)
            TextField("Percent used", text: $text)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11).monospacedDigit())
                .multilineTextAlignment(.trailing)
                .frame(width: 42)
                .disabled(!level.isOn)
                .focused($isFocused)
                .onSubmit(commit)
                .onChange(of: isFocused) { _, focused in if !focused { commit() } }
            Text("%").font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .onAppear { text = "\(level.percent)" }
        .onDisappear(perform: commit)
        .onChange(of: level) { _, new in text = "\(new.percent)" }
    }

    /// Applied when the field is left, not per keystroke: typing "95" must
    /// not pass through a 9% alert.
    private func commit() {
        let percent = Int(text.trimmingCharacters(in: .whitespaces)) ?? level.percent
        let new = AlertLevel(percent: percent, isOn: level.isOn)
        text = "\(new.percent)"
        if new != level { onChange(new) }
    }
}
