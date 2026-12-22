import Foundation

/// The one line under a key on the home screen: its text, whether it gets
/// the warning icon, and whether it is a warning (orange) rather than
/// secondary text. Kept out of the view so the self-test can check it.
public struct RowDetail: Equatable, Sendable {
    public let text: String
    public let showsIcon: Bool
    /// Orange: the key is blocked by an exhausted budget.
    public let isWarning: Bool

    /// One short line. Which budget binds, partial-view caveats and update
    /// age are deliberately left off the main screen; the footer carries a
    /// single "Updated" time for all rows.
    public static func make(for provider: Provider, state: ProviderState) -> RowDetail? {
        switch state {
        case .unconfigured:
            return RowDetail(text: "No key saved. Add one in Settings.", showsIcon: false, isWarning: false)
        case .failed(.unauthorized, _):
            return RowDetail(text: "Deleted or expired. Replace or remove it.", showsIcon: true, isWarning: false)
        case .failed(let error, _):
            return RowDetail(text: error.shortMessage, showsIcon: true, isWarning: false)
        case .blocked(let reading?, _, _) where provider.adapter.isSubscription:
            return subscription(reading, isWarning: true)
        case .blocked(let reading, let resetsAt, _):
            // Same shape as a healthy row, so the numbers are visible here
            // and not only in the detail screen.
            guard let shown = reading?.shown(provider.displayLevel), let limit = shown.limit else {
                return RowDetail(text: "Exhausted · \(Formatting.shortReset(resetsAt))", showsIcon: false, isWarning: true)
            }
            // The chosen budget's numbers; when another limit is what
            // stopped the key, name it ("Key limit reached").
            let blocker = reading?.binding
            let reason = (blocker != nil && blocker != shown)
                ? "\(blocker!.scope.shortLabel) reached"
                : Formatting.shortReset(of: shown, or: resetsAt)
            return RowDetail(
                text: "\(label(for: shown, level: provider.displayLevel)) · \(Formatting.dollars(shown.spent)) of "
                    + "\(Formatting.dollars(limit)) used · \(reason)",
                showsIcon: false, isWarning: true)
        default:
            if provider.adapter.isSubscription {
                return state.lastReading.flatMap { subscription($0, isWarning: false) }
            }
            // One line on every row; which budget it is, and the next limit,
            // are on the key's detail screen.
            guard let binding = state.lastReading?.shown(provider.displayLevel), let limit = binding.limit else {
                return state.lastReading?.balance.map {
                    RowDetail(text: $0.used.map { used in "Balance · \(Formatting.dollars(used)) used so far" }
                                ?? "Prepaid balance · no limit or reset date",
                              showsIcon: false, isWarning: false)
                }
            }
            if provider.adapter != .litellm {
                let reset = binding.periodLabel.map { "Resets \($0)" }
                let balance = state.lastReading?.balance.map { "Balance \(Formatting.money($0.amount, $0.currency))" }
                let used = "\(binding.scope.shortLabel) · \(Formatting.dollars(binding.spent)) of \(Formatting.dollars(limit)) used"
                return RowDetail(text: ([used, reset, balance] as [String?]).compactMap(\.self).joined(separator: " · "),
                                 showsIcon: false, isWarning: false)
            }
            return RowDetail(
                text: "\(label(for: binding, level: provider.displayLevel)) · \(Formatting.dollars(binding.spent)) of "
                    + "\(Formatting.dollars(limit)) used · "
                    + Formatting.shortReset(of: binding),
                showsIcon: false, isWarning: false)
        }
    }
}

extension RowDetail {
    /// Every limit the plan reports, the 5-hour one in front because its
    /// reset is the one people wait for: "5-hour 8% used, resets 17:40 ·
    /// Weekly 46%". A used-up limit goes first instead: it's what stops you.
    static func subscription(_ reading: UsageReading, isWarning: Bool, now: Date = Date()) -> RowDetail? {
        guard let binding = reading.binding else { return nil }
        let fiveHours = reading.constraints.first { $0.windowName == BudgetConstraint.fiveHours }
        let first = binding.isExhausted ? binding : fiveHours ?? binding
        let used = first.isExhausted ? "limit reached" : "\(Formatting.percentUsed(first)) used"
        var text = "\(first.windowName) \(used)"
        if first.resetsAt != nil { text += ", \(Formatting.windowReset(first.resetsAt, now: now).lowercasedFirst)" }
        for other in reading.constraints where other != first {
            text += " · \(other.windowName) \(Formatting.percentUsed(other))"
        }
        return RowDetail(text: text, showsIcon: false, isWarning: isWarning)
    }

    /// The row's label: the budget actually shown, plus a short reason when
    /// it isn't the one chosen on the Edit screen (that one isn't reported
    /// for this key), so the choice never looks ignored.
    public static func label(for shown: BudgetConstraint, level: DisplayLevel) -> String {
        let base = shown.scope.shortLabel
        switch level {
        case .key where shown.scope != .key:
            return "\(base) (no key limit set)"
        case .account where shown.scope != .teamMember && shown.scope != .user:
            return "\(base) (no account budget)"
        default:
            return base
        }
    }
}

extension ProviderError {
    /// Fits on one row; the full text lives in the editor.
    public var shortMessage: String {
        switch self {
        case .unauthorized: "Key not valid"
        case .forbidden: "Key can't read usage"
        case .rateLimited: "Busy, trying again soon"
        case .network: "Can't reach server"
        case .addressHasExtras: "Server address has extra parts"
        case .redirected: "Address forwards elsewhere"
        case .server(let status, _): "Server error \(status)"
        case .budgetExceeded: "Budget exhausted"
        case .keychainUnavailable: "Waiting for Keychain access"
        case .keychainLocked: "Keychain locked, retrying soon"
        case .toolMissing(let tool): "\(tool) not found on this Mac"
        case .signedOut(let tool): "Sign in to \(tool) to see your limits"
        case .toolUnreadable(let tool): "Can't read \(tool)'s limits right now"
        default: displayMessage
        }
    }
}
