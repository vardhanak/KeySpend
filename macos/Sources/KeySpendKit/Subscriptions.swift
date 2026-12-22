import Foundation

/// Claude's limits, by asking the installed Claude Code for `/usage`. That
/// command makes no model call and costs nothing. This app never reads the
/// sign-in itself.
public struct ClaudeSubscription: SubscriptionSource {
    static let tool = LocalTool(name: "Claude Code", command: "claude")

    /// The settings folder's name in the home folder; nil for the usual one.
    let profile: String?

    public init(profile: String? = nil) { self.profile = profile }

    private var environment: [String: String] {
        profile.map { ["CLAUDE_CONFIG_DIR": "\(NSHomeDirectory())/\($0)"] } ?? [:]
    }

    /// Other Claude sign-ins on this Mac: `~/.claude-<name>` folders that
    /// Claude Code has used. Only names are looked at, no file is opened.
    public static func otherProfiles(home: String = NSHomeDirectory()) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: home)) ?? [])
            .filter { $0.hasPrefix(".claude-") && FileManager.default.fileExists(atPath: "\(home)/\($0)/.claude.json") }
            .sorted()
    }

    /// Creates a second sign-in beside the usual one, which stays as it is.
    public static let addAccountCommand = "CLAUDE_CONFIG_DIR=\"$HOME/.claude-2\" claude auth login"

    /// The email Claude Code says it is signed in with.
    private func account() async -> String? {
        guard let data = try? await Self.tool.run(["auth", "status"], extra: environment, timeout: 15) else { return nil }
        return Self.parseAccount(data)
    }

    public static func parseAccount(_ data: Data) -> String? {
        let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (reply?["email"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    public func fetchLimits() async throws -> UsageReading {
        async let account = account()
        let limits = try await fetchUsage()
        return UsageReading(constraints: limits.constraints, currencyCode: nil, fetchedAt: limits.fetchedAt,
                            account: await account)
    }

    private func fetchUsage() async throws -> UsageReading {
        // No user settings and no MCP servers: a background check must not
        // set off the user's own hooks.
        let data = try await Self.tool.run([
            "-p", "/usage", "--output-format", "json", "--no-session-persistence",
            "--strict-mcp-config", "--setting-sources", "",
        ], extra: environment)
        return try Self.parse(data)
    }

    /// The reply is text for people:
    ///   Current session: 8% used · resets Dec 22 at 5:40pm (Asia/Calcutta)
    ///   Current week (all models): 46% used · resets Dec 24 at 1:30am (Asia/Calcutta)
    /// Weekly limits for a single model are left out: reaching one doesn't
    /// stop the others.
    public static func parse(_ data: Data, now: Date = Date()) throws -> UsageReading {
        guard let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = reply["result"] as? String, reply["is_error"] as? Bool != true
        else { throw ProviderError.toolUnreadable(tool.name) }
        var limits: [BudgetConstraint] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            if let (percent, reset) = limit(in: line, after: "Current session:", now: now) {
                limits.append(.window(.shortWindow, name: "5-hour", percentUsed: percent, resetsAt: reset))
            } else if let (percent, reset) = limit(in: line, after: "Current week (all models):", now: now)
                        ?? limit(in: line, after: "Current week:", now: now) {
                limits.append(.window(.longWindow, name: "Weekly", percentUsed: percent, resetsAt: reset))
            }
        }
        guard !limits.isEmpty else {
            // It answers with session costs instead when signed out or using
            // an API key. "Current …" lines we can't read are new wording.
            throw text.contains("Current ") ? ProviderError.toolUnreadable(tool.name) : .signedOut(tool.name)
        }
        return UsageReading(constraints: limits, currencyCode: nil, fetchedAt: now)
    }

    private static func limit(in line: String, after prefix: String, now: Date) -> (Double, Date?)? {
        guard line.hasPrefix(prefix),
              let match = line.dropFirst(prefix.count)
                .firstMatch(of: /^\s*(\d+(?:\.\d+)?)% used(?:.*?\bresets?\s+(.+))?$/),
              let percent = Double(match.1)
        else { return nil }
        return (percent, match.2.flatMap { resetDate(String($0), now: now) })
    }

    /// "Dec 22 at 5:40pm (Asia/Calcutta)", "Dec 24 at 1am (…)" or "5:40pm (…)".
    /// Nil when it says anything else: no date is better than a wrong one.
    static func resetDate(_ text: String, now: Date) -> Date? {
        guard let match = text.firstMatch(
            of: /^(?:([A-Z][a-z]{2}) (\d{1,2})(?:,)? (?:at )?)?(\d{1,2})(?::(\d{2}))?\s?([ap]m) \(([^)]+)\)/
        ), let zone = TimeZone(identifier: String(match.6)), let hour = Int(match.3), (1...12).contains(hour)
        else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var parts = DateComponents()
        parts.hour = hour % 12 + (match.5 == "pm" ? 12 : 0)
        parts.minute = match.4.flatMap { Int($0) } ?? 0
        // A little slack: a reset that has only just passed is still that one.
        let from = now.addingTimeInterval(-60 * 60)
        if let month = match.1, let day = match.2 {
            let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
            guard let index = months.firstIndex(of: String(month)) else { return nil }
            parts.month = index + 1
            parts.day = Int(day)
        }
        // The year isn't given: the next such moment.
        return calendar.nextDate(after: from, matching: parts, matchingPolicy: .nextTime)
    }
}

/// Codex limits, by asking the installed Codex over its app-server interface
/// (the one its own editor extensions use). This app never reads the sign-in.
public struct CodexSubscription: SubscriptionSource {
    static let tool = LocalTool(name: "Codex", command: "codex", extraPaths: [
        "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
        "/Applications/Codex.app/Contents/Resources/codex",
    ])
    private static let requestID = 2
    private static let request = """
        {"id":1,"method":"initialize","params":{"clientInfo":{"name":"keyspend","title":"KeySpend","version":"1"}}}
        {"method":"initialized"}
        {"id":\(requestID),"method":"account/rateLimits/read"}

        """

    public init() {}

    public func fetchLimits() async throws -> UsageReading {
        let data = try await Self.tool.run(["app-server"], input: Self.request) { Self.answer(in: $0) != nil }
        return try Self.parse(data)
    }

    /// The line answering our question, among other messages.
    private static func answer(in data: Data) -> [String: Any]? {
        for line in data.split(separator: UInt8(ascii: "\n")) {
            if let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
               message["id"] as? Int == requestID { return message }
        }
        return nil
    }

    public static func parse(_ data: Data, now: Date = Date()) throws -> UsageReading {
        guard let answer = answer(in: data) else { throw ProviderError.toolUnreadable(tool.name) }
        if let error = answer["error"] as? [String: Any] {
            let message = (error["message"] as? String ?? "").lowercased()
            throw message.contains("auth") || message.contains("log in") || message.contains("login")
                ? ProviderError.signedOut(tool.name) : .toolUnreadable(tool.name)
        }
        guard let result = answer["result"] as? [String: Any], let limits = result["rateLimits"] as? [String: Any]
        else { throw ProviderError.toolUnreadable(tool.name) }
        let windows = [(ConstraintScope.shortWindow, "primary"), (.longWindow, "secondary")]
            .compactMap { scope, key -> BudgetConstraint? in
                guard let window = limits[key] as? [String: Any],
                      let percent = (window["usedPercent"] as? NSNumber)?.doubleValue else { return nil }
                let reset = (window["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                let minutes = (window["windowDurationMins"] as? NSNumber)?.intValue
                return .window(scope, name: name(minutes: minutes, scope: scope), percentUsed: percent, resetsAt: reset)
            }
        guard !windows.isEmpty else { throw ProviderError.signedOut(tool.name) }
        return UsageReading(constraints: windows, currencyCode: nil, fetchedAt: now)
    }

    /// Named after what Codex reports, since it differs between plans.
    static func name(minutes: Int?, scope: ConstraintScope) -> String {
        guard let minutes, minutes > 0 else { return scope.shortLabel }
        switch minutes {
        case 10_080: return "Weekly"
        case 1_440: return "Daily"
        case let m where m % 1_440 == 0: return "\(m / 1_440)-day"
        case let m where m % 60 == 0: return "\(m / 60)-hour"
        default: return "\(minutes)-minute"
        }
    }
}
