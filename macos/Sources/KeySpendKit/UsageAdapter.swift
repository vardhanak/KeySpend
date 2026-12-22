import Foundation

/// What every provider integration must do. One protocol, one URLSession, no
/// HTTP abstraction layer underneath it.
public protocol UsageAdapter: Sendable {
    func fetchUsage(baseURL: URL, apiKey: Redacted) async throws -> UsageReading
    /// Same, but may skip identity lookups when the key's owner is already
    /// known (one call instead of two on LiteLLM).
    func fetchUsage(baseURL: URL, apiKey: Redacted, knownOwner: KeyOwner?) async throws -> UsageReading
}

public extension UsageAdapter {
    func fetchUsage(baseURL: URL, apiKey: Redacted, knownOwner: KeyOwner?) async throws -> UsageReading {
        try await fetchUsage(baseURL: baseURL, apiKey: apiKey)
    }
}


/// Answers with the redirect itself instead of following it, so a request can
/// only reach the address it was made for.
final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

/// A subscription whose limits come from a tool on this Mac, not a server.
public protocol SubscriptionSource: Sendable {
    func fetchLimits() async throws -> UsageReading
}

public enum AdapterFactory {
    public static func gateway(for kind: AdapterKind, session: URLSession) -> any UsageAdapter {
        kind == .litellm ? LiteLLMAdapter(session: session) : BalanceAdapter(kind: kind, session: session)
    }

    public static func subscription(for provider: Provider) -> (any SubscriptionSource)? {
        switch provider.adapter {
        case .litellm, .openrouter, .deepseek, .kimi, .vercel: nil
        case .claude: ClaudeSubscription(profile: provider.profile)
        case .codex: CodexSubscription()
        }
    }
}
