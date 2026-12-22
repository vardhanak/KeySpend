import Foundation

// MARK: - Constraints

/// Which budget a limit belongs to.
///
/// This distinction is the whole reason the app exists in this shape: a key can
/// report `max_budget: 100` while requests are actually refused by a
/// team-member budget of 50. Showing only the key budget would be a lie.
public enum ConstraintScope: String, Codable, Sendable, CaseIterable {
    case key
    case user
    case team
    case teamMember
    /// A subscription's shorter limit (Claude's 5 hours; whatever Codex reports).
    case shortWindow
    /// A subscription's longer limit (a week).
    case longWindow
    case unknown

    /// Subscription limits are percentages of a time window, not money.
    public var isWindow: Bool { self == .shortWindow || self == .longWindow }

    /// Lower wins a tie in `binding`.
    var tiePriority: Int {
        switch self {
        case .teamMember: 0
        case .user: 1
        case .key: 2
        case .team: 3
        case .longWindow: 4
        case .shortWindow: 5
        case .unknown: 6
        }
    }

    /// One word for the home row ("Account · $41 of $100 used").
    public var shortLabel: String {
        switch self {
        case .teamMember, .user: "Account"
        case .key: "Key limit"
        case .team: "Team pool"
        case .shortWindow: "Short limit"
        case .longWindow: "Long limit"
        case .unknown: "Budget"
        }
    }

    public var label: String {
        switch self {
        case .key: "Limit on this key"
        case .user: "Account budget"
        case .team: "Shared team pool"
        case .teamMember: "Your budget"
        case .shortWindow: "Short limit"
        case .longWindow: "Long limit"
        case .unknown: "Budget"
        }
    }
}

/// One budget limit, as reported by the provider. `spent` and `limit` are in
/// the provider's own currency unit; we never convert.
public struct BudgetConstraint: Codable, Sendable, Hashable, Identifiable {
    public let scope: ConstraintScope
    public let spent: Double
    public let limit: Double?
    public let resetsAt: Date?
    public let periodLabel: String?
    /// Stored optional so readings saved by older builds still decode.
    private let estimatedReset: Bool?

    /// True when `resetsAt` is KeySpend's assumption (LiteLLM's monthly reset
    /// on the 1st), not a date the gateway reported. Shown as "Resets ~1 Nov".
    public var resetIsEstimate: Bool { estimatedReset ?? false }

    public var id: String { "\(scope.rawValue)-\(limit ?? -1)" }

    public init(
        scope: ConstraintScope,
        spent: Double,
        limit: Double?,
        resetsAt: Date? = nil,
        periodLabel: String? = nil,
        resetIsEstimate: Bool = false
    ) {
        self.scope = scope
        self.spent = spent
        self.limit = limit
        self.resetsAt = resetsAt
        self.periodLabel = periodLabel
        self.estimatedReset = resetIsEstimate ? true : nil
    }

    /// A subscription limit: `percent` used of a window such as "5-hour".
    public static func window(
        _ scope: ConstraintScope, name: String, percentUsed: Double, resetsAt: Date?
    ) -> BudgetConstraint {
        BudgetConstraint(scope: scope, spent: min(100, max(0, percentUsed)), limit: 100,
                         resetsAt: resetsAt, periodLabel: name)
    }

    public static let fiveHours = "5-hour"

    /// "daily", "weekly" or "monthly", when the service gives that and no date.
    public var namedPeriod: String? {
        periodLabel.flatMap { ["daily", "weekly", "monthly"].contains($0) ? $0 : nil }
    }

    /// "5-hour", "Weekly": the name of a subscription limit.
    public var windowName: String { periodLabel ?? scope.shortLabel }

    /// Nil when the provider reports no limit for this scope: unlimited and
    /// unknown are different things, and neither is "zero left".
    public var remaining: Double? {
        guard let limit else { return nil }
        return max(0, limit - spent)
    }

    public var fractionUsed: Double? {
        guard let limit, limit > 0 else { return nil }
        return min(1, max(0, spent / limit))
    }

    public var isExhausted: Bool {
        guard let limit else { return false }
        return spent >= limit
    }
}

// MARK: - Reading

/// Prepaid money left at a service, in the currency it states.
public struct Balance: Codable, Sendable, Hashable {
    public let amount: Double
    public let currency: String
    /// Spent so far in total, when the service says.
    public let used: Double?

    public init(amount: Double, currency: String, used: Double? = nil) {
        self.amount = amount
        self.currency = currency
        self.used = used
    }
}

/// Everything we learned about one provider in a single refresh.
public struct UsageReading: Codable, Sendable, Hashable {
    public let constraints: [BudgetConstraint]
    public let currencyCode: String?
    public let fetchedAt: Date
    /// True when we know our view is partial, e.g. the key is in a team but we
    /// are not allowed to read that team's budget. Drives the "there may be
    /// other limits" note instead of implying this is the full picture.
    public let viewIsPartial: Bool
    public let partialReason: String?
    /// Who owns the key and which team it's in, learned from /key/info and
    /// remembered so later refreshes can skip that call. Nil on readings
    /// saved by older builds (they just do one full check).
    public let owner: KeyOwner?
    /// The account a subscription's numbers belong to, when its tool says.
    public let account: String?
    /// Prepaid money left, for services that report that.
    public let balance: Balance?

    public init(
        constraints: [BudgetConstraint],
        currencyCode: String?,
        fetchedAt: Date,
        viewIsPartial: Bool = false,
        partialReason: String? = nil,
        owner: KeyOwner? = nil,
        account: String? = nil,
        balance: Balance? = nil
    ) {
        self.constraints = constraints
        self.currencyCode = currencyCode
        self.fetchedAt = fetchedAt
        self.viewIsPartial = viewIsPartial
        self.partialReason = partialReason
        self.owner = owner
        self.account = account
        self.balance = balance
    }

    /// Fills scopes this reading could not see (a transient team or account
    /// lookup failure) from the previous reading, so a hiccup never swaps the
    /// real limit for the key's looser one. Only used when this view is
    /// partial; the key's own budget is always fresh.
    public func carryingForward(from previous: UsageReading?) -> UsageReading {
        guard viewIsPartial, let previous else { return self }
        let seen = Set(constraints.map(\.scope))
        let carried = previous.constraints.filter { $0.scope != .key && !seen.contains($0.scope) }
        guard !carried.isEmpty else { return self }
        return UsageReading(
            constraints: constraints + carried,
            currencyCode: currencyCode,
            fetchedAt: fetchedAt,
            viewIsPartial: true,
            partialReason: partialReason,
            owner: owner
        )
    }

    /// Your overall personal budget, when a per-key cap is what stops you
    /// first (e.g. key $10 left, account $30 left).
    ///
    /// Only then: when your own budget already binds, a looser key cap
    /// ("0 of 100, $100 left") never comes into play and reads as extra money
    /// you don't have.
    ///
    /// A team pool is shared by every member, so its "left" is not the
    /// viewer's money; it only appears once it is nearly drained (90%+),
    /// when it really can block everyone.
    /// When this key is blocked by its OWN cap while your account still has
    /// budget, the account budget with that room. Nil otherwise (including
    /// when the account budget itself is what ran out: then every key stops).
    public var accountRoomBehindKeyCap: BudgetConstraint? {
        guard let blocker = binding, blocker.scope == .key, blocker.isExhausted else { return nil }
        return constraints.first {
            ($0.scope == .teamMember || $0.scope == .user) && $0.limit != nil && ($0.remaining ?? 0) > 0.005
        }
    }

    /// The budget to show for a level: your account budget (team member
    /// budget first, then the account budget), or the key's own cap. Falls back to the one that runs out first when the
    /// chosen one isn't reported for this key.
    public func shown(_ level: DisplayLevel) -> BudgetConstraint? {
        let limited = constraints.filter { $0.limit != nil }
        let pick: BudgetConstraint?
        switch level {
        case .account: pick = limited.first { $0.scope == .teamMember } ?? limited.first { $0.scope == .user }
        case .key: pick = limited.first { $0.scope == .key }
        }
        return pick ?? binding
    }

    /// Whether the gateway reports this level for the key at all.
    public func has(_ level: DisplayLevel) -> Bool {
        let limited = constraints.filter { $0.limit != nil }
        switch level {
        case .account: return limited.contains { $0.scope == .teamMember || $0.scope == .user }
        case .key: return limited.contains { $0.scope == .key }
        }
    }

    /// The other limits beside `shown`, for the detail screen: account and
    /// key always, the shared team pool only once it's 90%+ used.
    public func otherLimits(besides shown: BudgetConstraint?) -> [BudgetConstraint] {
        constraints
            .filter { $0.limit != nil && $0 != shown }
            .filter { $0.scope != .team || ($0.fractionUsed ?? 0) >= 0.9 }
            .sorted { ($0.remaining ?? .infinity) < ($1.remaining ?? .infinity) }
    }

    /// The constraint that will block you first: smallest remaining headroom.
    /// Constraints with no limit can never bind, so they are skipped.
    ///
    /// Ties (e.g. two budgets both at zero) go to the more used one, then to
    /// the budget a person thinks of as theirs, so an exhausted member budget
    /// isn't reported as the key's.
    public var binding: BudgetConstraint? {
        constraints
            .filter { $0.limit != nil }
            .min { lhs, rhs in
                // Amounts within half a cent are equal: the gateway's floats
                // differ in the 14th decimal for budgets that are really the
                // same ($13.533033755 vs $13.533033754999998).
                let l = lhs.remaining ?? .infinity, r = rhs.remaining ?? .infinity
                if abs(l - r) >= 0.005 { return l < r }
                let lf = lhs.fractionUsed ?? 0, rf = rhs.fractionUsed ?? 0
                if abs(lf - rf) >= 0.0001 { return lf > rf }
                return lhs.scope.tiePriority < rhs.scope.tiePriority
            }
    }
}

/// A key's owner and team, as /key/info reported them at `checkedAt`.
public struct KeyOwner: Codable, Sendable, Hashable {
    public let userID: String?
    public let teamID: String?
    public let checkedAt: Date
    /// The key has a cap of its own. Only /key/info reports it, so such a key
    /// always gets the full check: the cap may be what runs out first.
    public let keyCapped: Bool

    public init(userID: String?, teamID: String?, checkedAt: Date = Date(), keyCapped: Bool = false) {
        self.userID = userID
        self.teamID = teamID
        self.checkedAt = checkedAt
        self.keyCapped = keyCapped
    }

    /// Readings saved before `keyCapped` existed don't say: assume a cap, so
    /// the next refresh does the full check and finds out.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        userID = try c.decodeIfPresent(String.self, forKey: .userID)
        teamID = try c.decodeIfPresent(String.self, forKey: .teamID)
        checkedAt = try c.decode(Date.self, forKey: .checkedAt)
        keyCapped = try c.decodeIfPresent(Bool.self, forKey: .keyCapped) ?? true
    }
}

// MARK: - Provider state

/// Per-provider state. Deliberately an enum with payloads rather than a set of
/// booleans, so "blocked with a known reset" and "blocked, reset unknown"
/// cannot collapse into each other.
public enum ProviderState: Sendable, Hashable {
    case unconfigured
    case idle
    /// Carries the previous reading so the panel keeps showing the last
    /// known number (with its age) instead of blanking to a spinner.
    case refreshing(previous: UsageReading?)
    case ready(UsageReading)
    /// A budget was refused by the provider. `resetsAt` is nil when the
    /// provider did not tell us when it lifts -- we never guess a date.
    case blocked(reading: UsageReading?, resetsAt: Date?, scope: ConstraintScope)
    case failed(ProviderError, previous: UsageReading? = nil)

    public var lastReading: UsageReading? {
        switch self {
        case .ready(let reading): reading
        case .blocked(let reading, _, _): reading
        case .refreshing(let previous): previous
        case .failed(_, let previous): previous
        default: nil
        }
    }

    public var isRefreshing: Bool {
        if case .refreshing = self { return true }
        return false
    }

    public var isBlocked: Bool {
        if case .blocked = self { return true }
        return false
    }
}

public enum ProviderError: Error, Sendable, Hashable {
    case notConfigured
    case badBaseURL
    case insecureBaseURL
    /// The address carries a sign-in or a query, which may hold a secret and
    /// would be saved in a plain file.
    case addressHasExtras
    /// The server answered with a redirect. Not followed: a key goes only to
    /// the address it was entered for.
    case redirected
    case unauthorized
    case forbidden
    case rateLimited(retryAfter: Date?)
    case server(status: Int, message: String?)
    case network(String)
    case decoding(String)
    /// The key exists but Keychain would not hand it over (access denied).
    case keychainUnavailable
    /// The Keychain was locked (e.g. just after wake): temporary, retried
    /// on the next refresh, unlike a refusal.
    case keychainLocked
    /// The tool a subscription is read through isn't on this Mac.
    case toolMissing(String)
    /// The tool is there, but not signed in with a subscription.
    case signedOut(String)
    /// The tool gave no answer we understand (timeout, new wording).
    case toolUnreadable(String)
    /// The gateway refused the call because a budget is spent.
    case budgetExceeded(scope: ConstraintScope, spent: Double?, limit: Double?)

    /// Safe to show. Provider text is run through `Sanitizer` before it gets
    /// anywhere near this.
    public var displayMessage: String {
        switch self {
        case .notConfigured: "Not set up yet."
        case .badBaseURL: "That server address isn't valid."
        case .insecureBaseURL: "The server address must start with https://."
        case .addressHasExtras: "Enter only the server address, without a sign-in or anything after “?” or “#”."
        case .redirected: "This address forwards to another one. Enter the address it leads to."
        case .unauthorized: "The server didn't accept this key. Paste a current one."
        case .forbidden: "This key isn't allowed to read usage."
        case .rateLimited: "The server is busy. Trying again shortly."
        case .server(let status, let message):
            if let message, !message.isEmpty { "Server error \(status): \(Sanitizer.clean(message))" }
            else { "Server error \(status)." }
        case .network(let detail): "Couldn't reach the server. \(Sanitizer.clean(detail))"
        case .decoding(let detail): "The server sent an unexpected reply. \(Sanitizer.clean(detail))"
        case .keychainUnavailable: "KeySpend isn't allowed to read its keys from Keychain. Click Allow at the top of the panel, then choose Always Allow."
        case .keychainLocked: "Keychain was locked. KeySpend will try again on the next refresh."
        case .toolMissing(let tool): "\(tool) wasn't found on this Mac. Install it and sign in, then refresh."
        case .signedOut(let tool): "\(tool) didn't report any subscription limits. Sign in to \(tool) with your subscription, then refresh."
        case .toolUnreadable(let tool): "\(tool) didn't give an answer this app understands. It may be busy, or a new version may have changed its reply."
        case .budgetExceeded(let scope, _, _): "\(scope.label) is exhausted. AI requests will fail until it resets or is raised."
        }
    }
}
