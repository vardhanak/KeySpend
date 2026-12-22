import Foundation

public enum AdapterKind: String, Codable, Sendable, CaseIterable {
    case litellm
    case openrouter, deepseek, kimi, vercel
    /// A Claude subscription, read by asking the installed Claude Code.
    case claude
    /// A ChatGPT subscription's Codex limits, read by asking the installed Codex.
    case codex

    public var label: String {
        switch self {
        case .litellm: "LiteLLM gateway"
        case .openrouter: "OpenRouter"
        case .deepseek: "DeepSeek"
        case .kimi: "Kimi"
        case .vercel: "Vercel AI Gateway"
        case .claude: "Claude"
        case .codex: "Codex"
        }
    }

    /// Subscriptions have no server address and no API key: the numbers come
    /// from a tool the user is already signed in to.
    public var isSubscription: Bool { self == .claude || self == .codex }

    /// The kinds that are added with an API key.
    public static var keyed: [AdapterKind] { allCases.filter { !$0.isSubscription } }

    /// The service's own address. Nil for a gateway, where the user types it.
    public var fixedAddress: URL? {
        switch self {
        case .openrouter: URL(string: "https://openrouter.ai")
        case .deepseek: URL(string: "https://api.deepseek.com")
        case .kimi: URL(string: "https://api.moonshot.ai")
        case .vercel: URL(string: "https://ai-gateway.vercel.sh")
        case .litellm, .claude, .codex: nil
        }
    }

    public static var subscriptions: [AdapterKind] { allCases.filter(\.isSubscription) }
}

/// A configured provider. Note what is *not* here: the API key. Only the id
/// is stored in preferences; the secret lives in the Keychain under that id,
/// so renaming a provider can never orphan its key.
public struct Provider: Codable, Sendable, Hashable, Identifiable {
    public let id: UUID
    public var displayName: String
    public var baseURL: String
    public var adapter: AdapterKind
    /// Which budget this key's home row shows. Chosen on the Add/Edit screen.
    public var displayLevel: DisplayLevel
    /// Which sign-in of a subscription's tool this is: the name of its
    /// settings folder in the home folder (".claude-work"). Nil: the usual one.
    public var profile: String?

    public init(
        id: UUID = UUID(),
        displayName: String,
        baseURL: String,
        adapter: AdapterKind = .litellm,
        displayLevel: DisplayLevel = .account,
        profile: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.baseURL = baseURL
        self.adapter = adapter
        self.displayLevel = displayLevel
        self.profile = profile
    }

    /// Tolerant decoding: an unknown or missing adapter (e.g. a list saved by
    /// a newer version) falls back to LiteLLM instead of making the whole
    /// list unreadable.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        displayName = try c.decode(String.self, forKey: .displayName)
        baseURL = (try? c.decode(String.self, forKey: .baseURL)) ?? ""
        let raw = (try? c.decode(String.self, forKey: .adapter)) ?? AdapterKind.litellm.rawValue
        adapter = AdapterKind(rawValue: raw) ?? .litellm
        // Missing or unknown (lists saved before the choice, a briefly
        // offered "limiting", or a newer version): the account budget.
        let level = (try? c.decode(String.self, forKey: .displayLevel)) ?? ""
        displayLevel = DisplayLevel(rawValue: level) ?? .account
        profile = try? c.decodeIfPresent(String.self, forKey: .profile)
    }

    /// Rejects anything that isn't a plain HTTPS address. A key sent over http://
    /// is a key handed to the network.
    public func validatedBaseURL() throws -> URL {
        if let fixed = adapter.fixedAddress { return fixed }
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              url.host != nil
        else { throw ProviderError.badBaseURL }
        guard scheme == "https" else { throw ProviderError.insecureBaseURL }
        guard url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
        else { throw ProviderError.addressHasExtras }
        return url
    }
}

/// The budget a key's home row is about.
public enum DisplayLevel: String, Codable, Sendable, CaseIterable {
    /// Your budget: the team member budget, or the account budget (default).
    case account
    /// The key's own spending cap.
    case key

    public var label: String {
        switch self {
        case .account: "Account"
        case .key: "Key limit"
        }
    }
}

public enum ProviderLimits {
    /// Soft cap. The Add button disables here; existing configs over the cap
    /// still load, because silently dropping a user's provider is worse.
    public static let recommendedMaximum = 10
}
