import AppKit
import UserNotifications
import KeySpendKit

/// Shows budget alerts as macOS notifications.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    /// UserNotifications crashes without an app bundle (`swift run KeySpend`).
    private let isAvailable = Bundle.main.bundleIdentifier != nil

    override init() {
        super.init()
        if isAvailable { UNUserNotificationCenter.current().delegate = self }
    }

    /// Asks once; macOS remembers the answer and returns it at once after.
    @discardableResult
    func requestPermission() async -> Bool {
        guard isAvailable else { return false }
        return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func isDenied() async -> Bool {
        guard isAvailable else { return false }
        return await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }

    func post(_ alert: BudgetAlert) async {
        // Waits for the answer, so an alert raised while macOS is still
        // asking for permission isn't lost.
        guard await requestPermission() else { return }
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        content.sound = .default
        // Same identifier per key or limit: a newer alert replaces the older one.
        let request = UNNotificationRequest(identifier: alert.id, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    /// Hands the notice to macOS to show at `date`, replacing any earlier one
    /// for this subscription. Nil just removes it.
    func plan(_ notice: (alert: BudgetAlert, date: Date)?, for id: UUID) async {
        guard isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        let planned = await center.pendingNotificationRequests().map(\.identifier)
            .filter { $0.hasPrefix(AlertRules.resetNoticePrefix(id)) }
        if let notice, planned == [notice.alert.id] { return }
        center.removePendingNotificationRequests(withIdentifiers: planned)
        guard let notice, await requestPermission() else { return }
        let content = UNMutableNotificationContent()
        content.title = notice.alert.title
        content.body = notice.alert.body
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, notice.date.timeIntervalSinceNow), repeats: false)
        try? await center.add(UNNotificationRequest(identifier: notice.alert.id, content: content, trigger: trigger))
    }

    static func openSystemSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    /// Show the banner even while the panel is open.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }
}
