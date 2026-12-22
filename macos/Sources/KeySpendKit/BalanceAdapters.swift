import Foundation

/// Prepaid services with a documented "how much is left" call that an
/// ordinary API key may use. One small reader per service; addresses are
/// fixed, so a key can only ever go to the service it belongs to.
struct BalanceAdapter: UsageAdapter {
    let kind: AdapterKind
    let session: URLSession

    func fetchUsage(baseURL: URL, apiKey: Redacted) async throws -> UsageReading {
        switch kind {
        case .openrouter:
            let key = try await get("api/v1/key", baseURL, apiKey)
            // Some organization keys may not see the account's credits; the
            // key's own numbers still count then.
            let credits: [String: Any]?
            do { credits = try await get("api/v1/credits", baseURL, apiKey) } catch ProviderError.forbidden { credits = nil }
            return try Self.openRouter(key: key, credits: credits)
        case .deepseek: return try Self.deepSeek(await get("user/balance", baseURL, apiKey))
        case .kimi: return try Self.kimi(await get("v1/users/me/balance", baseURL, apiKey))
        case .vercel: return try Self.vercel(await get("v1/credits", baseURL, apiKey))
        case .litellm, .claude, .codex: throw ProviderError.notConfigured
        }
    }

    private func get(_ path: String, _ baseURL: URL, _ apiKey: Redacted) async throws -> [String: Any] {
        var request = URLRequest(url: baseURL.appendingPathComponent(path), timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(apiKey.reveal())", forHTTPHeaderField: "Authorization")
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request, delegate: NoRedirects()) } catch {
            throw ProviderError.network(error.localizedDescription)
        }
        // The body of an error is never passed on: it can hold personal details.
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200..<300: break
        case 401: throw ProviderError.unauthorized
        case 403: throw ProviderError.forbidden
        case 429: throw ProviderError.rateLimited(retryAfter: nil)
        case let status: throw ProviderError.server(status: status, message: nil)
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Self.unexpected }
        return object
    }

    private static let unexpected = ProviderError.decoding("No balance in it.")

    /// Amounts arrive as numbers or as text, depending on the service.
    private static func number(_ value: Any?) -> Double? {
        let number = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
        return number.flatMap { $0.isFinite ? $0 : nil }
    }

    private static func reading(_ limits: [BudgetConstraint], _ balance: Balance?) -> UsageReading {
        UsageReading(constraints: limits, currencyCode: balance?.currency ?? "USD", fetchedAt: Date(), balance: balance)
    }

    static func openRouter(key: [String: Any], credits: [String: Any]?) throws -> UsageReading {
        guard let data = key["data"] as? [String: Any] else { throw unexpected }
        var limits: [BudgetConstraint] = []
        if let limit = number(data["limit"]) {
            // What's left counts from the last reset; `usage` is all-time.
            guard let left = number(data["limit_remaining"]) else { throw unexpected }
            limits = [BudgetConstraint(scope: .key, spent: limit - left, limit: limit,
                                       periodLabel: data["limit_reset"] as? String)]
        }
        var balance: Balance?
        if let account = credits?["data"] as? [String: Any],
           let bought = number(account["total_credits"]), let used = number(account["total_usage"]) {
            balance = Balance(amount: bought - used, currency: "USD", used: used)
        }
        return reading(limits, balance)
    }

    static func deepSeek(_ reply: [String: Any]) throws -> UsageReading {
        let all = ((reply["balance_infos"] as? [[String: Any]]) ?? []).compactMap { info -> Balance? in
            guard let amount = number(info["total_balance"]), let currency = info["currency"] as? String else { return nil }
            return Balance(amount: amount, currency: currency)
        }
        // One entry per currency; an account is normally funded in one.
        guard let balance = all.first(where: { $0.amount > 0 }) ?? all.first else { throw unexpected }
        return reading([], balance)
    }

    static func kimi(_ reply: [String: Any]) throws -> UsageReading {
        guard let amount = number((reply["data"] as? [String: Any])?["available_balance"]) else { throw unexpected }
        return reading([], Balance(amount: amount, currency: "USD"))
    }

    static func vercel(_ reply: [String: Any]) throws -> UsageReading {
        guard let amount = number(reply["balance"]) else { throw unexpected }
        return reading([], Balance(amount: amount, currency: "USD", used: number(reply["total_used"])))
    }
}
