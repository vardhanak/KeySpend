import SwiftUI
import KeySpendKit

/// The Settings footer: app version and the update check.
struct GeneralSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Text("Version \(AppInfo.version)")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Spacer()
            updateControl
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var updateControl: some View {
        if AppInfo.updateFeedURL == nil {
            EmptyView()
        } else if model.isCheckingForUpdate {
            ProgressView().controlSize(.small)
        } else if let update = model.availableUpdate, let url = update.url {
            Link("Download \(update.version)", destination: url)
                .font(.system(size: 10, weight: .medium))
        } else {
            Button(model.updateCheckResult ?? "Check for updates") {
                Task { await model.checkForUpdate() }
            }
            .buttonStyle(.borderless)
            .font(.system(size: 10))
        }
    }
}
