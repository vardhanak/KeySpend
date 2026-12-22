import SwiftUI
import ServiceManagement
import Observation
import KeySpendKit

/// Thin layer between the UI and KeySpendKit. Owns no business rules of its
/// own: anything worth testing lives in the kit.
@MainActor
@Observable
final class AppModel {
    let settings: SettingsStore
    let coordinator: UsageCoordinator
    let notifier = Notifier()

    /// Settings stay inside the menu-bar panel. A separate window is easy to
    /// lose in an accessory app because there is no Dock icon to return to.
    enum Route: Equatable {
        case usage
        case apiList
        case editor(EditorTarget)
    }

    enum EditorTarget: Equatable {
        case new
        case existing(Provider)
    }

    var route: Route = .usage

    init() {
        let store = SettingsStore()
        self.settings = store
        self.coordinator = UsageCoordinator(settings: store)
        configureAsAccessoryApp()
        coordinator.onAlert = { [notifier] alert in Task { await notifier.post(alert) } }
        coordinator.onResetNotice = { [notifier] id, notice in Task { await notifier.plan(notice, for: id) } }
        if store.alerts.isOn, hasProviders { Task { await notifier.requestPermission() } }
        startEventRefreshes()
        updateAlertChecks()
        Task { await self.checkForUpdate() }
        enableOpenAtLogin()
        Task { await store.finishRemovals() }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.clearCopiedKey() } }
    }

    /// Always opens at login; there is no setting for it. Registering is
    /// idempotent, and if someone disables it in System Settings → Login
    /// Items, macOS keeps it disabled (this call doesn't override that).
    private func enableOpenAtLogin() {
        try? SMAppService.mainApp.register()
    }

    var providers: [Provider] { settings.providers }
    var hasProviders: Bool { !settings.providers.isEmpty }

    /// Where the editor's back button returns: the usage list or Settings,
    /// whichever opened it.
    private(set) var editorOrigin: Route = .usage

    func go(_ route: Route) {
        if case .editor = route, !isEditor(self.route) { editorOrigin = self.route }
        self.route = route
    }

    /// Next open starts on the usage list rather than a half-finished form.
    /// Leaving the panel to copy a server address or key closes it, so an
    /// Add/Edit form in progress must survive; other screens go home.
    func panelDidClose() {
        if isEditor(route) { return }
        route = .usage
    }

    /// What has been typed into the Add/Edit form, kept outside the view so
    /// it survives the panel closing and reopening. Memory only, never saved
    /// to disk (it may hold an API key). Cleared on save, back or remove.
    struct EditorDraft: Equatable {
        var target: EditorTarget
        var kind: AdapterKind = .litellm
        var name: String
        var baseURL: String
        var apiKey: String
        var displayLevel: DisplayLevel = .account
    }
    var editorDraft: EditorDraft?

    /// The clipboard's change count after a key was copied to it.
    private var copiedKey: Int?

    /// Copies a key and clears it again after 60 s, or when the app quits, if
    /// the clipboard still holds it. Here and not in the form, so closing the
    /// panel doesn't cancel it.
    func copyKey(_ key: String) {
        let count = KeyField.copy(key)
        copiedKey = count
        DispatchQueue.main.asyncAfter(deadline: .now() + KeyField.clearAfter) {
            KeyField.clearIfUnchanged(count)
        }
    }

    private func clearCopiedKey() {
        if let copiedKey { KeyField.clearIfUnchanged(copiedKey) }
    }

    private func isEditor(_ route: Route) -> Bool {
        if case .editor = route { return true }
        return false
    }

    func setSubscription(_ kind: AdapterKind, profile: String? = nil, isOn: Bool) {
        if isOn {
            let provider = settings.addSubscription(kind, profile: profile)
            if settings.alerts.isOn { Task { await notifier.requestPermission() } }
            Task { await coordinator.refresh(provider, force: true) }
        } else if let provider = settings.subscription(kind, profile: profile) {
            settings.remove(id: provider.id)
            coordinator.remove(id: provider.id)
            Task { await notifier.plan(nil, for: provider.id) }
        }
    }

    func refreshAll(force: Bool = false, maxAge: TimeInterval? = nil) async {
        await coordinator.refreshAll(force: force, maxAge: maxAge)
    }

    func refresh(_ provider: Provider, force: Bool = true) async {
        await coordinator.refresh(provider, force: force)
    }

    // MARK: - When refreshes happen
    //
    // On events:
    //  - at launch (so the first open already has current numbers),
    //  - after waking from sleep or unlocking the screen,
    //  - when the panel is opened (PanelView), or the refresh button is used.
    // And every 15 minutes, only while an alert threshold is switched on.

    private var wakeObserver: WakeObserver?

    private func startEventRefreshes() {
        Task { await self.refreshAll() }
        wakeObserver = WakeObserver { [weak self] in
            // Wi-Fi usually needs a few seconds after wake; refreshing at
            // once would show every row as "Can't reach server".
            Task {
                try? await Task.sleep(for: .seconds(5))
                await self?.refreshAll()
            }
        }
    }

    // MARK: - Alerts

    static let alertCheckInterval: Duration = .seconds(15 * 60)
    private var alertChecks: Task<Void, Never>?

    func setAlert(_ level: AlertLevel, at index: Int) {
        guard settings.alerts.levels.indices.contains(index) else { return }
        settings.alerts.levels[index] = level
        updateAlertChecks()
        if level.isOn { Task { await notifier.requestPermission() } }
    }

    func setFiveHourReset(_ isOn: Bool) {
        settings.alerts.fiveHourReset = isOn
        updateAlertChecks()
        for provider in providers { coordinator.planResetNotice(for: provider.id) }
    }

    func setLowBalance(_ value: AlertSettings.LowBalance) {
        settings.alerts.lowBalance = value
        updateAlertChecks()
        if value.isOn { Task { await notifier.requestPermission() } }
    }

    /// Runs the 15-minute check while any threshold is on, so an alert isn't
    /// held back until the panel is next opened.
    private func updateAlertChecks() {
        guard settings.alerts.isOn else {
            alertChecks?.cancel()
            alertChecks = nil
            return
        }
        guard alertChecks == nil else { return }
        alertChecks = Task { [weak self] in
            // The suspending clock stops during sleep; waking has its own
            // refresh, once the network is back.
            while (try? await Task.sleep(for: Self.alertCheckInterval, tolerance: .seconds(60), clock: .suspending)) != nil {
                await self?.refreshAll()
            }
        }
    }

    // MARK: - Updates

    /// A newer release than this build, when the feed lists one.
    var availableUpdate: UpdateInfo?
    var isCheckingForUpdate = false
    /// Short outcome of a manual check, e.g. "Up to date".
    var updateCheckResult: String?

    /// Once at launch and when asked from Settings; never on a timer.
    func checkForUpdate() async {
        guard let feed = AppInfo.updateFeedURL, !isCheckingForUpdate else { return }
        isCheckingForUpdate = true
        defer { isCheckingForUpdate = false }
        switch await UpdateCheck.check(
            feed: feed, current: AppInfo.version, session: UsageCoordinator.leanSession
        ) {
        case .available(let info):
            availableUpdate = info
            updateCheckResult = nil
        case .upToDate:
            availableUpdate = nil
            updateCheckResult = "Up to date"
        case .failed:
            // Keep any update already found; just say this check didn't work.
            updateCheckResult = "Couldn't check. Try again"
        }
    }

    /// Opening the popover must be immediate. `UsageCoordinator` hydrates its
    /// state from disk in `init`, so this starts the network check only after
    /// SwiftUI has had a chance to draw the cached value. While the request is
    /// running, ProviderRow deliberately keeps displaying that old value.
    func refreshAfterPanelAppears() {
        Task { [weak self] in
            // Yield one turn to the renderer. This is noticeably different
            // from making the popover wait for a slow gateway response.
            await Task.yield()
            guard let self else { return }
            // Every open refreshes (exhausted keys excepted). The few-second
            // floor only absorbs a quick close-and-reopen.
            await self.refreshAll(maxAge: 5)
        }
    }
}
