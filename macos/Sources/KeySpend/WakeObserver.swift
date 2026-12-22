import AppKit

/// Calls `onReturn` when the Mac wakes from sleep or the screen is unlocked,
/// so the numbers are current when you come back. Event-driven only: no
/// timer, nothing runs while the Mac is idle.
@MainActor
final class WakeObserver {
    private var tokens: [NSObjectProtocol] = []

    init(onReturn: @escaping @MainActor () -> Void) {
        let fire: @Sendable (Notification) -> Void = { _ in
            MainActor.assumeIsolated { onReturn() }
        }
        tokens.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: fire))
        tokens.append(DistributedNotificationCenter.default().addObserver(
            forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main, using: fire))
    }
}
