import Foundation
import Observation

/// Non-secret configuration, in UserDefaults. Secrets never appear here.
@MainActor
@Observable
public final class SettingsStore {
    private let defaults: UserDefaults
    private let providersKey = "providers.v1"
    private let cacheKey = "lastReadings.v1"
    private let alertsKey = "alerts.v1"
    private let sentAlertsKey = "alertsSent.v1"
    private let removalsKey = "keyRemovals.v1"
    private let deleteKey: @Sendable (UUID) throws -> Void

    public private(set) var providers: [Provider]

    /// Alert thresholds, one set for every key.
    public var alerts: AlertSettings {
        didSet {
            guard alerts != oldValue, let data = try? JSONEncoder().encode(alerts) else { return }
            defaults.set(data, forKey: alertsKey)
        }
    }

    /// Alerts already sent (see AlertRules), so a relaunch doesn't repeat them.
    var sentAlerts: [String: SentAlert] {
        didSet {
            guard sentAlerts != oldValue, let data = try? JSONEncoder().encode(sentAlerts) else { return }
            defaults.set(data, forKey: sentAlertsKey)
        }
    }

    /// Providers are mirrored to a file written synchronously and atomically,
    /// so quitting right after an edit can never lose them to UserDefaults'
    /// asynchronous flush. UserDefaults stays as a migration/fallback source.
    private let fileURL: URL?

    public init(defaults: UserDefaults = .standard, directory: URL? = nil,
                deleteKey: @escaping @Sendable (UUID) throws -> Void = { try KeychainStore.delete(for: $0) }) {
        self.defaults = defaults
        self.deleteKey = deleteKey
        self.alerts = defaults.data(forKey: alertsKey)
            .flatMap { try? JSONDecoder().decode(AlertSettings.self, from: $0) } ?? AlertSettings()
        self.sentAlerts = defaults.data(forKey: sentAlertsKey)
            .flatMap { try? JSONDecoder().decode([String: SentAlert].self, from: $0) } ?? [:]
        let dir = directory ?? AppFolder.url
        if let dir { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        self.fileURL = dir?.appendingPathComponent("providers.json")

        let fileData = fileURL.flatMap { try? Data(contentsOf: $0) }
        if let fileData, let decoded = try? JSONDecoder().decode([Provider].self, from: fileData) {
            self.providers = decoded
            return  // already on disk as-is; nothing to write
        }
        if let fileData, let fileURL {
            // Present but unreadable: never overwrite it. Keep it beside the
            // new list so nothing the user saved is lost.
            let stamp = Int(Date().timeIntervalSince1970)
            let aside = fileURL.deletingLastPathComponent()
                .appendingPathComponent("providers.unreadable-\(stamp).json")
            try? fileData.write(to: aside, options: .atomic)
        }
        if let data = defaults.data(forKey: providersKey),
           let decoded = try? JSONDecoder().decode([Provider].self, from: data) {
            self.providers = decoded
        } else {
            self.providers = []
        }
        persist()
    }

    /// The entries that have an API key (everything but subscriptions).
    public var keyProviders: [Provider] { providers.filter { !$0.adapter.isSubscription } }

    /// Subscriptions don't count towards the cap.
    public var canAddMore: Bool { keyProviders.count < ProviderLimits.recommendedMaximum }

    public func subscription(_ kind: AdapterKind, profile: String? = nil) -> Provider? {
        providers.first { $0.adapter == kind && $0.profile == profile }
    }

    /// Starts tracking a subscription, once per account.
    @discardableResult
    public func addSubscription(_ kind: AdapterKind, profile: String? = nil) -> Provider {
        if let existing = subscription(kind, profile: profile) { return existing }
        let provider = Provider(displayName: kind.label, baseURL: "", adapter: kind, profile: profile)
        add(provider)
        return provider
    }

    public func add(_ provider: Provider) {
        providers.append(provider)
        persist()
    }

    public func update(_ provider: Provider) {
        guard let index = providers.firstIndex(where: { $0.id == provider.id }) else { return }
        providers[index] = provider
        persist()
    }

    /// Removes the provider and its secret together, so no orphaned Keychain
    /// item is left behind.
    public func remove(id: UUID) {
        let hasKey = providers.contains { $0.id == id && !$0.adapter.isSubscription }
        providers.removeAll { $0.id == id }
        // A subscription has no key, so it never touches the Keychain.
        if hasKey {
            pendingRemovals.append(id.uuidString)
            Task { await finishRemovals() }
        }
        var cache = cachedReadings()
        cache.removeValue(forKey: id.uuidString)
        persistCache(cache)
        sentAlerts = sentAlerts.filter { !$0.key.hasPrefix(id.uuidString) }
        persist()
    }

    /// Removed entries whose key is still in the Keychain: access was refused
    /// or it was locked. Remembered, so a removed key never stays behind.
    private(set) var pendingRemovals: [String] {
        get { defaults.stringArray(forKey: removalsKey) ?? [] }
        set { newValue.isEmpty ? defaults.removeObject(forKey: removalsKey) : defaults.set(newValue, forKey: removalsKey) }
    }

    /// Deletes those keys. Runs on removal, and at launch for what is left.
    public func finishRemovals() async {
        let deleteKey = deleteKey
        for id in pendingRemovals.compactMap(UUID.init) {
            // Keychain can block (or prompt); never on the main thread.
            let isDeleted = await Task.detached { (try? deleteKey(id)) != nil }.value
            if isDeleted { pendingRemovals.removeAll { $0 == id.uuidString } }
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(providers) else { return }
        defaults.set(data, forKey: providersKey)
        defaults.synchronize()
        if let fileURL { try? data.write(to: fileURL, options: .atomic) }
    }

    // MARK: - Last-known readings
    //
    // Cached so the panel can show something the instant it opens. Always
    // rendered with its age, never passed off as current.

    public func cachedReadings() -> [String: UsageReading] {
        guard let data = defaults.data(forKey: cacheKey),
              let decoded = try? JSONDecoder().decode([String: UsageReading].self, from: data)
        else { return [:] }
        return decoded
    }

    public func clearCachedReading(for id: UUID) {
        var cache = cachedReadings()
        guard cache.removeValue(forKey: id.uuidString) != nil else { return }
        persistCache(cache)
    }

    public func cacheReading(_ reading: UsageReading, for id: UUID) {
        var cache = cachedReadings()
        cache[id.uuidString] = reading
        persistCache(cache)
    }

    private func persistCache(_ cache: [String: UsageReading]) {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        defaults.set(data, forKey: cacheKey)
        defaults.synchronize()
    }
}
