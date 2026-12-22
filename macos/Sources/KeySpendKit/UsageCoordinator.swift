import Foundation
import Observation
import Darwin

/// Owns provider state and refresh policy.
///
/// Shape of a refresh: collect inputs on the main actor, do the network work
/// off it concurrently, then apply results back on the main actor. Keeping the
/// concurrent section free of actor-isolated calls is what keeps this legible
/// (and what Swift 6's isolation checker is happiest with).
@MainActor
@Observable
public final class UsageCoordinator {
    public private(set) var states: [UUID: ProviderState] = [:]
    public private(set) var isRefreshing = false
    /// When the last refresh finished. Keys that failed say so on their own
    /// row, so this is the honest "Updated …" time for the panel.
    public private(set) var lastRefreshed: Date?

    public let settings: SettingsStore
    /// Called when a fresh result crosses an alert threshold.
    @ObservationIgnored public var onAlert: ((BudgetAlert) -> Void)?
    /// Called after each fresh subscription reading with the notice to show
    /// when its 5-hour limit starts over; nil cancels an earlier one.
    @ObservationIgnored public var onResetNotice: ((UUID, (alert: BudgetAlert, date: Date)?) -> Void)?
    private let session: URLSession
    private let subscriptionSource: @Sendable (Provider) -> (any SubscriptionSource)?
    /// Provider id -> the moment we may safely call it again. Set when a
    /// provider refuses on budget grounds.
    private var suppressedUntil: [UUID: Date] = [:]
    /// In-memory Keychain cache so opening the menu bar panel never blocks the
    /// main thread on repeated SecItemCopyMatching calls.
    private var keyCache: [UUID: Redacted] = [:]
    /// Bumped whenever a provider's key changes or the provider is removed.
    /// A fetch started under an older generation is discarded on arrival, so
    /// an in-flight request can't re-cache an old key or resurrect a row.
    private var generation: [UUID: Int] = [:]
    /// Providers with a fetch running, so a Save-triggered refresh and a
    /// background refresh never fetch the same key twice at once.
    private var inFlight: Set<UUID> = []
    /// Minimum age before an automatic panel-open check re-queries the server.
    private let freshnessWindow: TimeInterval = 60

    /// No response cache: gateway answers are read once and thrown away, and
    /// URLSession.shared would otherwise keep copies of them in memory.
    public static let leanSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        return URLSession(configuration: config)
    }()

    public init(
        settings: SettingsStore, session: URLSession = UsageCoordinator.leanSession,
        subscriptionSource: @escaping @Sendable (Provider) -> (any SubscriptionSource)? = { AdapterFactory.subscription(for: $0) }
    ) {
        self.subscriptionSource = subscriptionSource
        self.settings = settings
        self.session = session
        hydrateFromCache()
    }

    public var providers: [Provider] { settings.providers }

    /// True when at least one key is waiting for Keychain access the user
    /// refused; the panel shows one banner with an Allow button for it.
    public var needsKeychainAccess: Bool {
        states.values.contains { if case .failed(.keychainUnavailable, _) = $0 { true } else { false } }
    }

    private func hydrateFromCache() {
        let cache = settings.cachedReadings()
        for provider in settings.providers {
            if let reading = cache[provider.id.uuidString] {
                if let found = reading.binding, found.isExhausted {
                    // Survives relaunch: an exhausted key waits for its reset
                    // date (or the daily check), counted from when it was
                    // last checked, not from this launch.
                    let reading = provider.adapter == .litellm ? Self.withResetFallback(reading) : reading
                    let binding = reading.binding ?? found
                    suppress(provider.id, until: binding.resetsAt, checkedAt: reading.fetchedAt)
                    states[provider.id] = .blocked(
                        reading: reading, resetsAt: binding.resetsAt, scope: binding.scope
                    )
                } else {
                    states[provider.id] = .ready(reading)
                }
            } else {
                // Keychain is read lazily, off the main actor, on first refresh.
                states[provider.id] = .idle
            }
        }
    }

    /// The name to show. With several accounts of one plan, each says which
    /// it is: the account, or its folder until the tool has told us.
    public func title(for provider: Provider) -> String {
        guard provider.adapter.isSubscription,
              settings.providers.filter({ $0.adapter == provider.adapter }).count > 1
        else { return provider.displayName }
        let account = state(for: provider).lastReading?.account ?? provider.profile.map { "~/\($0)" }
        return account.map { "\(provider.displayName) · \($0)" } ?? provider.displayName
    }

    public func state(for provider: Provider) -> ProviderState {
        states[provider.id] ?? .idle
    }

    public func invalidateKey(for id: UUID) {
        keyCache.removeValue(forKey: id)
        generation[id, default: 0] += 1
    }

    /// Forgets everything read for a provider, e.g. after its server address
    /// changed: numbers from the old server must not be shown or projected.
    public func resetReadings(for id: UUID) {
        generation[id, default: 0] += 1
        states[id] = .idle
        suppressedUntil.removeValue(forKey: id)
        keyCache.removeValue(forKey: id)
        settings.clearCachedReading(for: id)
    }

    /// Shows a reading obtained elsewhere (the editor's Test) as current, so
    /// saving right after a test doesn't repeat the same heavy lookup.
    public func seed(_ reading: UsageReading, for id: UUID) {
        generation[id, default: 0] += 1
        settings.cacheReading(reading, for: id)
        if let binding = reading.binding, binding.isExhausted {
            suppress(id, until: binding.resetsAt, checkedAt: reading.fetchedAt)
            states[id] = .blocked(reading: reading, resetsAt: binding.resetsAt, scope: binding.scope)
        } else {
            suppressedUntil.removeValue(forKey: id)
            states[id] = .ready(reading)
        }
        checkAlerts(for: id)
    }

    public func remove(id: UUID) {
        generation[id, default: 0] += 1
        states.removeValue(forKey: id)
        suppressedUntil.removeValue(forKey: id)
        keyCache.removeValue(forKey: id)
    }

    /// Refreshes every provider concurrently. One provider failing must never
    /// blank out the others: each result is applied to its own slot.
    ///
    /// - force: also re-check exhausted keys (manual refresh).
    /// - maxAge: skip readings younger than this; defaults to the freshness
    ///   window. Opening the panel passes a few seconds so it always updates.
    public func refreshAll(force: Bool = false, maxAge: TimeInterval? = nil) async {
        guard !isRefreshing else { return }
        // The refresh button (and the panel's Allow button) may ask macOS for
        // Keychain access again after an earlier refusal.
        if force { KeychainStore.allowAskingAgain() }
        isRefreshing = true
        defer {
            isRefreshing = false
            lastRefreshed = Date()
        }

        var jobs: [FetchJob] = []
        for provider in settings.providers {
            switch prepare(provider, force: force, maxAge: maxAge ?? freshnessWindow) {
            case .skip:
                continue
            case .settled(let state):
                states[provider.id] = state
            case .go(let job):
                markRefreshing(provider.id)
                jobs.append(job)
            }
        }
        guard !jobs.isEmpty else { return }

        for job in jobs { inFlight.insert(job.id) }
        await withTaskGroup(of: FetchOutcome.self) { group in
            for job in jobs {
                group.addTask { await Self.run(job) }
            }
            // Shown as each arrives: a subscription check takes seconds and
            // must not hold up the gateways' numbers.
            for await outcome in group {
                inFlight.remove(outcome.id)
                apply(outcome)
            }
        }
        Self.returnFreedMemory()
    }

    /// Replies are tiny on current gateways, but the fallback path for older
    /// ones (/user/info) can be megabytes; hand freed pages back so the
    /// footprint doesn't ratchet.
    private static func returnFreedMemory() {
        malloc_zone_pressure_relief(nil, 0)
    }

    public func refresh(_ provider: Provider, force: Bool = false) async {
        switch prepare(provider, force: force, maxAge: freshnessWindow) {
        case .skip:
            return
        case .settled(let state):
            states[provider.id] = state
        case .go(let job):
            markRefreshing(provider.id)
            inFlight.insert(job.id)
            let outcome = await Self.run(job)
            inFlight.remove(job.id)
            apply(outcome)
            Self.returnFreedMemory()
        }
    }

    /// Shows a spinner over the last reading while a refresh runs, except
    /// for a key in an error state: that keeps showing its error (e.g. "Key
    /// not valid") rather than flashing its last good number, which would
    /// make a dead key look alive for a moment.
    private func markRefreshing(_ id: UUID) {
        if case .failed = states[id] { return }
        states[id] = .refreshing(previous: states[id]?.lastReading)
    }

    // MARK: - Phases

    private struct FetchJob: Sendable {
        let id: UUID
        let generation: Int
        let source: Source
    }

    private enum Source: Sendable {
        /// `owner`: known owner/team, to refresh with one call instead of two.
        case gateway(URL, adapter: any UsageAdapter, cachedKey: Redacted?, owner: KeyOwner?)
        case subscription(any SubscriptionSource)
    }

    private struct FetchOutcome: Sendable {
        let id: UUID
        let generation: Int
        let loadedKey: Redacted?
        let result: Result<UsageReading, ProviderError>
    }

    private enum Preparation {
        case go(FetchJob)
        case settled(ProviderState)
        case skip
    }

    private func prepare(_ provider: Provider, force: Bool, maxAge: TimeInterval) -> Preparation {
        // A budget refusal means further calls are pointless until it lifts.
        // Honour that window unless the user explicitly forces a check.
        if !force, let until = suppressedUntil[provider.id], until > Date() { return .skip }

        if inFlight.contains(provider.id) { return .skip }

        // Keychain access was denied: asking again on every refresh would
        // pop the password prompt every few minutes. Wait for the user to
        // refresh by hand or re-enter the key.
        if !force, case .failed(.keychainUnavailable, _) = states[provider.id] { return .skip }

        // Avoid re-querying on every quick menu-bar open if we just fetched a
        // fresh reading moments ago.
        let maxAge = provider.adapter.isSubscription ? max(maxAge, freshnessWindow) : maxAge
        if !force,
           case .ready(let reading) = states[provider.id],
           Date().timeIntervalSince(reading.fetchedAt) < maxAge {
            return .skip
        }

        if let source = subscriptionSource(provider) {
            return .go(FetchJob(id: provider.id, generation: generation[provider.id, default: 0],
                                source: .subscription(source)))
        }

        // The Keychain read happens inside the job, off the main actor, so a
        // slow or prompting Keychain never freezes the panel.
        do {
            return .go(FetchJob(
                id: provider.id,
                generation: generation[provider.id, default: 0],
                source: .gateway(
                    try provider.validatedBaseURL(), adapter: AdapterFactory.gateway(for: provider.adapter, session: session),
                    cachedKey: keyCache[provider.id],
                    owner: Self.reusableOwner(states[provider.id]?.lastReading?.owner, force: force)
                )
            ))
        } catch let error as ProviderError {
            return .settled(.failed(error))
        } catch {
            return .settled(.failed(.badBaseURL))
        }
    }

    /// How long a key's owner/team from /key/info is trusted before asking
    /// again. Keys rarely move between teams; a day catches it.
    public static let ownerRecheck: TimeInterval = 24 * 60 * 60

    /// The remembered owner, unless it's missing, a day old, or the refresh
    /// button asked for a full check.
    public static func reusableOwner(_ owner: KeyOwner?, force: Bool, now: Date = Date()) -> KeyOwner? {
        // A capped key needs /key/info every time (the only call that
        // reports the cap, which may run out first), so no shortcut.
        guard !force, let owner, !owner.keyCapped, now.timeIntervalSince(owner.checkedAt) < ownerRecheck else { return nil }
        return owner
    }

    /// Keychain reads can block for as long as a password prompt is open.
    /// Doing that on a dedicated queue keeps Swift's shared worker threads
    /// free, so other keys keep refreshing meanwhile.
    private static let keychainQueue = DispatchQueue(label: "KeySpend.keychain")

    private static func loadKeyOffPool(_ id: UUID) async throws -> Redacted? {
        try await withCheckedThrowingContinuation { continuation in
            keychainQueue.async {
                continuation.resume(with: Result { try KeychainStore.load(for: id) })
            }
        }
    }

    private static func run(_ job: FetchJob) async -> FetchOutcome {
        func outcome(_ key: Redacted?, _ result: Result<UsageReading, ProviderError>) -> FetchOutcome {
            FetchOutcome(id: job.id, generation: job.generation, loadedKey: key, result: result)
        }
        let url: URL, adapter: any UsageAdapter, owner: KeyOwner?
        var key: Redacted?
        switch job.source {
        case .subscription(let source):
            do {
                return outcome(nil, .success(try await source.fetchLimits()))
            } catch {
                return outcome(nil, .failure(error as? ProviderError ?? .network(error.localizedDescription)))
            }
        case .gateway(let address, let reader, let cachedKey, let knownOwner):
            (url, key, adapter, owner) = (address, cachedKey, reader, knownOwner)
        }
        if key == nil {
            do {
                key = try await Self.loadKeyOffPool(job.id)
            } catch where KeychainStore.isLocked(error) {
                return outcome(nil, .failure(.keychainLocked))  // retried next refresh
            } catch {
                // Refused or unreadable is not the same as "no key saved".
                return outcome(nil, .failure(.keychainUnavailable))
            }
        }
        guard let apiKey = key, !apiKey.isEmpty else {
            return outcome(nil, .failure(.notConfigured))
        }
        do {
            let reading = try await adapter.fetchUsage(baseURL: url, apiKey: apiKey, knownOwner: owner)
            return outcome(apiKey, .success(reading))
        } catch let error as ProviderError {
            return outcome(apiKey, .failure(error))
        } catch {
            return outcome(apiKey, .failure(.network(error.localizedDescription)))
        }
    }

    /// Plans (or cancels) the 5-hour notice for one subscription.
    public func planResetNotice(for id: UUID) {
        guard var provider = settings.providers.first(where: { $0.id == id }), provider.adapter.isSubscription,
              let state = states[id] else { return }
        // An error says nothing about the limit: keep what was planned.
        if case .failed = state { return }
        provider.displayName = title(for: provider)
        onResetNotice?(id, AlertRules.resetNotice(provider, state: state, settings: settings.alerts))
    }

    /// Compares a result that just arrived with the alert thresholds.
    private func checkAlerts(for id: UUID) {
        planResetNotice(for: id)
        guard settings.alerts.isOn, let state = states[id],
              var provider = settings.providers.first(where: { $0.id == id })
        else { return }
        provider.displayName = title(for: provider)
        var sent = settings.sentAlerts
        let alerts = AlertRules.evaluateAll(provider, state: state, settings: settings.alerts, sent: &sent)
        settings.sentAlerts = sent
        for alert in alerts { onAlert?(alert) }
    }

    private func apply(_ outcome: FetchOutcome) {
        // Stale: the key changed or the provider was removed mid-flight.
        guard outcome.generation == generation[outcome.id, default: 0],
              settings.providers.contains(where: { $0.id == outcome.id })
        else { return }
        if let key = outcome.loadedKey { keyCache[outcome.id] = key }
        defer { checkAlerts(for: outcome.id) }
        if case .failure(.notConfigured) = outcome.result {
            states[outcome.id] = .unconfigured
            return
        }
        switch outcome.result {
        case .success(let fresh):
            let reading = fresh.carryingForward(from: states[outcome.id]?.lastReading)
            settings.cacheReading(reading, for: outcome.id)
            // The gateway can report a budget already spent out even when the
            // read succeeds; reflect that rather than showing "0 left" as if
            // calls would still go through.
            if let binding = reading.binding, binding.isExhausted {
                suppress(outcome.id, until: binding.resetsAt)
                states[outcome.id] = .blocked(
                    reading: reading, resetsAt: binding.resetsAt, scope: binding.scope
                )
            } else {
                suppressedUntil.removeValue(forKey: outcome.id)
                states[outcome.id] = .ready(reading)
            }
        case .failure(.budgetExceeded(let scope, let spent, let limit)):
            // A refusal is a reading in its own right: it says which budget
            // is spent and, usually, by how much.
            let previous = states[outcome.id]?.lastReading
            // The refusal carries no reset date; an earlier reading of the
            // same budget usually does.
            // Without one, LiteLLM's monthly budgets reset on the 1st at
            // 00:00 UTC, so assume that.
            let known = previous?.constraints.first { $0.scope == scope && $0.resetsAt != nil }
                ?? previous?.binding.flatMap { $0.resetsAt == nil ? nil : $0 }
            let resetsAt = known?.resetsAt ?? Self.firstOfNextMonthUTC(after: Date())
            let estimated = known.map(\.resetIsEstimate) ?? true
            let reading: UsageReading? = limit.map {
                UsageReading(
                    constraints: [BudgetConstraint(
                        scope: scope, spent: spent ?? $0, limit: $0, resetsAt: resetsAt,
                        resetIsEstimate: estimated
                    )],
                    currencyCode: previous?.currencyCode,
                    fetchedAt: Date()
                )
            } ?? previous
            if let reading { settings.cacheReading(reading, for: outcome.id) }
            suppress(outcome.id, until: resetsAt)
            states[outcome.id] = .blocked(reading: reading, resetsAt: resetsAt, scope: scope)
        case .failure(.unauthorized):
            // The key was deleted or expired: its old numbers no longer mean
            // anything. Forget them, so a relaunch shows "Checking…" rather
            // than a stale percentage.
            settings.clearCachedReading(for: outcome.id)
            states[outcome.id] = .failed(.unauthorized, previous: nil)
        case .failure(let error):
            // Keep the last good reading visible alongside the error: a stale
            // number labelled with its age beats no number at all.
            states[outcome.id] = .failed(error, previous: states[outcome.id]?.lastReading)
        }
    }

    /// An exhausted key is checked again at whichever comes first:
    ///  - its reset date (the real one, or the 1st of next month), so a
    ///    normal monthly reset shows up straight away;
    ///  - 24 hours after its last check, so an admin raising the limit or
    ///    resetting spend mid-month shows up within a day.
    /// The refresh button checks it immediately regardless. Nothing runs on a
    /// timer of its own: it happens on the next launch, wake, open or alert check.
    public static let exhaustedRecheck: TimeInterval = 24 * 60 * 60

    private func suppress(_ id: UUID, until resetsAt: Date?, checkedAt: Date = Date()) {
        // The monthly fallback date is LiteLLM's; any other limit without
        // a reset time is simply checked again next time.
        if resetsAt == nil, settings.providers.first(where: { $0.id == id }).map({ $0.adapter != .litellm }) == true {
            suppressedUntil.removeValue(forKey: id)
            return
        }
        suppressedUntil[id] = Self.recheckTime(resetsAt: resetsAt, checkedAt: checkedAt)
    }

    public static func recheckTime(resetsAt: Date?, checkedAt: Date) -> Date {
        let daily = checkedAt.addingTimeInterval(exhaustedRecheck)
        let reset = resetsAt ?? firstOfNextMonthUTC(after: checkedAt)
        return min(reset, daily)
    }

    /// 00:00 UTC on the 1st of the month after `date`: when LiteLLM's monthly
    /// budgets reset. The same moment everywhere; each Mac shows it in its own
    /// time zone (05:30 on the 1st in India, the evening of the 31st in the US).
    public static func firstOfNextMonthUTC(after date: Date) -> Date {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let monthStart = utc.date(from: utc.dateComponents([.year, .month], from: date))!
        return utc.date(byAdding: .month, value: 1, to: monthStart)!
    }

    /// A saved reading whose limit has no reset date (from a refusal) gets
    /// the 1st-of-next-month date, counted from when it was read.
    static func withResetFallback(_ reading: UsageReading) -> UsageReading {
        guard reading.constraints.contains(where: { $0.resetsAt == nil && $0.limit != nil && !$0.scope.isWindow }) else { return reading }
        let fallback = firstOfNextMonthUTC(after: reading.fetchedAt)
        return UsageReading(
            constraints: reading.constraints.map {
                guard $0.resetsAt == nil, $0.limit != nil else { return $0 }
                return BudgetConstraint(scope: $0.scope, spent: $0.spent, limit: $0.limit,
                                        resetsAt: fallback, periodLabel: $0.periodLabel,
                                        resetIsEstimate: true)
            },
            currencyCode: reading.currencyCode,
            fetchedAt: reading.fetchedAt,
            viewIsPartial: reading.viewIsPartial,
            partialReason: reading.partialReason,
            owner: reading.owner
        )
    }

    public func suppressionLifts(for id: UUID) -> Date? {
        guard let date = suppressedUntil[id], date > Date() else { return nil }
        return date
    }
}
