import Foundation

/// One alert threshold: "tell me when a key has used 90%".
public struct AlertLevel: Codable, Sendable, Hashable {
    /// Percent of the budget used, 1...100.
    public var percent: Int
    public var isOn: Bool

    public init(percent: Int, isOn: Bool = true) {
        self.percent = min(100, max(1, percent))
        self.isOn = isOn
    }

    /// Clamps values from the settings file the same way as typed ones.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(percent: try c.decode(Int.self, forKey: .percent), isOn: try c.decode(Bool.self, forKey: .isOn))
    }
}

/// The alert thresholds, one set for every key.
public struct AlertSettings: Codable, Sendable, Hashable {
    public var levels: [AlertLevel]
    /// For prepaid balances, which have no limit to take a percentage of: tell
    /// me when less than this is left, in the balance's own currency.
    public var lowBalance = LowBalance()
    /// Tell me when a subscription's 5-hour limit has started over.
    public var fiveHourReset = true

    public struct LowBalance: Codable, Sendable, Hashable {
        public var amount: Double
        public var isOn: Bool
        public init(amount: Double = 5, isOn: Bool = true) {
            self.amount = min(100_000, max(0.01, amount))
            self.isOn = isOn
        }
    }

    /// Settings saved before balances existed don't mention them.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        levels = try c.decode([AlertLevel].self, forKey: .levels)
        lowBalance = (try? c.decode(LowBalance.self, forKey: .lowBalance)) ?? LowBalance()
        fiveHourReset = (try? c.decode(Bool.self, forKey: .fiveHourReset)) ?? true
    }

    public init(levels: [AlertLevel] = [50, 90, 100].map { AlertLevel(percent: $0) }) {
        self.levels = levels
    }

    public var isOn: Bool { levels.contains(where: \.isOn) || lowBalance.isOn || fiveHourReset }

    /// The highest switched-on threshold that `percentUsed` has reached.
    func highestReached(_ percentUsed: Double) -> Int? {
        // The epsilon absorbs float noise: 0.9 * 100 can be 89.99999999999999.
        levels.filter { $0.isOn && percentUsed + 1e-9 >= Double($0.percent) }.map(\.percent).max()
    }
}

/// What was last announced for one budget of one key, so an alert is sent
/// once per crossing and not again on every refresh or relaunch.
public struct SentAlert: Codable, Sendable, Hashable {
    public let percent: Int
    /// The budget's reset date at that time; once it passes, alerts start over.
    public let resetsAt: Date?
}

/// A notification to show.
public struct BudgetAlert: Sendable, Hashable {
    public let providerID: UUID
    public let title: String
    public let body: String
    /// A newer alert with the same id replaces the older one on screen.
    public let id: String

    init(providerID: UUID, title: String, body: String, id: String? = nil) {
        self.providerID = providerID
        self.title = title
        self.body = body
        self.id = id ?? providerID.uuidString
    }
}

/// Decides when a budget alert is due. Pure, so the self-test covers it.
public enum AlertRules {
    /// Every alert that is due. A key has one budget on the home screen; a
    /// subscription's limits are each watched on their own, since either one
    /// stops the work.
    public static func evaluateAll(
        _ provider: Provider, state: ProviderState, settings: AlertSettings,
        sent: inout [String: SentAlert], now: Date = Date()
    ) -> [BudgetAlert] {
        guard provider.adapter.isSubscription else {
            return [evaluate(provider, state: state, settings: settings, sent: &sent, now: now),
                    lowBalance(provider, state: state, settings: settings, sent: &sent)].compactMap(\.self)
        }
        let reading: UsageReading
        switch state {
        case .ready(let fresh), .blocked(.some(let fresh), _, _): reading = fresh
        default: return []
        }
        var due: [BudgetAlert] = []
        for window in reading.constraints {
            let key = "\(provider.id.uuidString)|\(window.scope.rawValue)"
            guard let fraction = window.fractionUsed,
                  newlyReached(fraction * 100, reset: window.resetsAt, key: key, settings: settings, sent: &sent, now: now)
            else { continue }
            let limit = "\(provider.displayName): \(window.windowName) limit"
            due.append(BudgetAlert(
                providerID: provider.id,
                title: window.isExhausted ? "\(limit) reached" : "\(limit) \(Formatting.percentUsed(window)) used",
                body: Formatting.windowReset(window.resetsAt, now: now),
                id: key
            ))
        }
        return due
    }

    /// - sent: what was announced before, keyed by provider and budget.
    ///   Updated in place.
    public static func evaluate(
        _ provider: Provider, state: ProviderState, settings: AlertSettings,
        sent: inout [String: SentAlert], now: Date = Date()
    ) -> BudgetAlert? {
        // Only fresh results count: an error or a running refresh says
        // nothing new about the budget.
        let budget: BudgetConstraint?
        let scope: ConstraintScope
        let percent: Double
        let reset: Date?
        var isBlocked = false
        switch state {
        case .ready(let reading):
            // The budget this key shows on the home screen.
            guard let shown = reading.shown(provider.displayLevel), let fraction = shown.fractionUsed else { return nil }
            (budget, scope, percent, reset) = (shown, shown.scope, fraction * 100, shown.resetsAt)
        case .blocked(let reading, let resetsAt, let blockedScope):
            // The row says "Exhausted" whichever budget ran out: name that one.
            let blocker = reading?.constraints.first { $0.scope == blockedScope && $0.limit != nil }
            (budget, scope, percent, reset) = (blocker, blockedScope, 100, blocker?.resetsAt ?? resetsAt)
            isBlocked = true
        default:
            return nil
        }

        let prefix = provider.id.uuidString + "|"
        if !isBlocked, let reading = state.lastReading {
            rearmOthers(reading, prefix: prefix, except: scope, sent: &sent)
        }

        let key = prefix + scope.rawValue
        guard newlyReached(percent, reset: reset, key: key, settings: settings, sent: &sent, now: now) else { return nil }
        return BudgetAlert(
            providerID: provider.id,
            title: isBlocked ? "\(provider.displayName): budget exhausted" : "\(provider.displayName): \(Int(percent + 1e-9))% used",
            body: body(budget, scope: scope, reset: reset)
        )
    }

    /// The notice to show when a used 5-hour limit starts over, and when.
    /// Nil when there is none to wait for.
    public static func resetNotice(
        _ provider: Provider, state: ProviderState, settings: AlertSettings, now: Date = Date()
    ) -> (alert: BudgetAlert, date: Date)? {
        guard settings.fiveHourReset, provider.adapter.isSubscription,
              let window = state.lastReading?.constraints.first(where: { $0.windowName == BudgetConstraint.fiveHours }),
              window.spent > 0, let date = window.resetsAt, date > now
        else { return nil }
        return (BudgetAlert(
            providerID: provider.id, title: "\(provider.displayName): 5-hour limit has reset",
            body: "A new 5-hour limit is available.",
            id: "\(resetNoticePrefix(provider.id))\(Int(date.timeIntervalSince1970 / 60))"
        ), date)
    }

    public static func resetNoticePrefix(_ id: UUID) -> String { "\(id.uuidString)|reset|" }

    /// Once when the balance falls below the amount; again only after it has
    /// been topped up above it.
    private static func lowBalance(
        _ provider: Provider, state: ProviderState, settings: AlertSettings, sent: inout [String: SentAlert]
    ) -> BudgetAlert? {
        let balance: Balance
        switch state {
        case .ready(let reading), .blocked(.some(let reading), _, _):
            guard let reported = reading.balance else { return nil }
            balance = reported
        default: return nil
        }
        let key = "\(provider.id.uuidString)|balance"
        guard balance.amount < settings.lowBalance.amount else { sent.removeValue(forKey: key); return nil }
        guard settings.lowBalance.isOn, sent[key] == nil else { return nil }
        sent[key] = SentAlert(percent: 100, resetsAt: nil)
        return BudgetAlert(
            providerID: provider.id, title: "\(provider.displayName): \(Formatting.money(balance.amount, balance.currency)) left",
            body: "Balance is below \(Formatting.money(settings.lowBalance.amount, balance.currency))", id: key)
    }

    /// True when a threshold is crossed that wasn't announced yet; notes it.
    private static func newlyReached(
        _ percent: Double, reset: Date?, key: String, settings: AlertSettings,
        sent: inout [String: SentAlert], now: Date
    ) -> Bool {
        if let last = sent[key] {
            // A new budget period, even if usage is already high again.
            let periodEnded = last.resetsAt.map { $0 <= now && reset != nil && reset != $0 } ?? false
            // Dropped below what was announced: reset, or the limit was raised.
            if periodEnded || percent + 1e-9 < Double(last.percent) {
                sent[key] = settings.highestReached(percent).flatMap {
                    periodEnded ? nil : SentAlert(percent: $0, resetsAt: reset)
                }
            }
        }

        guard let reached = settings.highestReached(percent), reached > (sent[key]?.percent ?? 0) else { return false }
        sent[key] = SentAlert(percent: reached, resetsAt: reset)
        return true
    }

    /// Budgets not shown right now (e.g. a key limit that blocked the key
    /// last month) start over once they have room again.
    private static func rearmOthers(
        _ reading: UsageReading, prefix: String, except scope: ConstraintScope, sent: inout [String: SentAlert]
    ) {
        for other in ConstraintScope.allCases where other != scope {
            guard let last = sent[prefix + other.rawValue] else { continue }
            let used = reading.constraints.first { $0.scope == other && $0.limit != nil }?.fractionUsed
            // Not reported, but the key works: it can't be exhausted.
            let dropped = used.map { $0 * 100 + 1e-9 < Double(last.percent) } ?? (last.percent == 100)
            if dropped { sent.removeValue(forKey: prefix + other.rawValue) }
        }
    }

    private static func body(_ budget: BudgetConstraint?, scope: ConstraintScope, reset: Date?) -> String {
        guard let budget, let limit = budget.limit else {
            return "\(scope.shortLabel) · \(Formatting.shortReset(reset))"
        }
        return "\(scope.shortLabel) · \(Formatting.dollars(budget.spent)) of \(Formatting.dollars(limit)) used · "
            + Formatting.shortReset(of: budget, or: reset)
    }
}
