import Foundation
import Security

/// Per-provider API keys in the login keychain, a file on this Mac.
///
/// All keys live in ONE Keychain item (a JSON map keyed by provider UUID), so
/// a launch costs a single Keychain access prompt however many APIs exist.
/// Keys are keyed by UUID, never display name: renaming a provider must not
/// strand its secret.
public enum KeychainStore {
    public static let service = "io.github.vardhanak.KeySpend"

    public enum Failure: Error, CustomStringConvertible {
        case status(OSStatus)
        case malformed

        public var description: String {
            switch self {
            case .status(let code): "Keychain error \(code)"
            case .malformed: "Stored key could not be read"
            }
        }
    }

    private static let bundleAccount = "bundle.v1"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: String]?
    /// When the user last refused access. Other keys in the same refresh
    /// then fail straight away instead of each raising its own prompt.
    nonisolated(unsafe) private static var refusedAt: Date?
    private static let refusalMemory: TimeInterval = 60

    /// Forget a refusal, so the next read asks macOS again (the panel's
    /// Allow button, the refresh button, or saving a key).
    public static func allowAskingAgain() {
        lock.lock(); refusedAt = nil; lock.unlock()
    }

    /// True for "the Keychain is locked right now", which passes by itself.
    public static func isLocked(_ error: Error) -> Bool {
        if case Failure.status(let code) = error { return code == errSecInteractionNotAllowed }
        return false
    }

    private static func query(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            // The default, stated so it can't change by accident: never in
            // iCloud Keychain.
            kSecAttrSynchronizable as String: false,
        ]
    }

    private static func readItem(account: String) throws -> Data? {
        var q = query(account: account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure.status(status) }
        return result as? Data
    }

    private static func loadBundle() throws -> [String: String] {
        if let cache { return cache }
        var map: [String: String] = [:]
        if let data = try readItem(account: bundleAccount) {
            guard let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
                throw Failure.malformed
            }
            map = decoded
        }
        cache = map
        return map
    }

    private static func storeBundle(_ map: [String: String]) throws {
        let data = try JSONEncoder().encode(map)
        let q = query(account: bundleAccount)
        let status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = q
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let add = SecItemAdd(item as CFDictionary, nil)
            guard add == errSecSuccess else { throw Failure.status(add) }
        } else if status != errSecSuccess {
            throw Failure.status(status)
        }
        cache = map
    }

    public static func save(_ key: String, for id: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        refusedAt = nil
        var map = try loadBundle()
        map[id.uuidString] = key
        try storeBundle(map)
    }

    public static func load(for id: UUID) throws -> Redacted? {
        lock.lock(); defer { lock.unlock() }
        if let refusedAt, Date().timeIntervalSince(refusedAt) < refusalMemory {
            throw Failure.status(errSecAuthFailed)
        }
        let map: [String: String]
        do {
            map = try loadBundle()
        } catch Failure.status(let code) where code == errSecAuthFailed || code == errSecUserCanceled {
            refusedAt = Date()
            throw Failure.status(code)
        }
        return map[id.uuidString].map(Redacted.init)
    }

    /// Which saved entry already holds this exact key, among the given
    /// entries. The comparison happens here so the secrets never leave the
    /// Keychain layer. Nil when the key is new (or Keychain can't be read).
    public static func owner(of key: String, among ids: [UUID]) -> UUID? {
        // Nothing saved to compare against: don't touch the Keychain at all
        // (on a new build that read would raise a prompt for no reason).
        guard !ids.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let map = try? loadBundle() else { return nil }
        return owner(of: key, in: map, among: ids)
    }

    /// Pure core of `owner(of:among:)`, for tests.
    public static func owner(of key: String, in map: [String: String], among ids: [UUID]) -> UUID? {
        let wanted = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return nil }
        return ids.first { map[$0.uuidString] == wanted }
    }

    public static func delete(for id: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        var map = try loadBundle()
        if map.removeValue(forKey: id.uuidString) != nil { try storeBundle(map) }
    }

}
