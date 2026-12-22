import Foundation

/// Reads budget state from a LiteLLM gateway.
///
/// Shaped around these responses:
///  - GET /key/info  -> max_budget, spend, budget_duration, budget_reset_at,
///                      user_id, team_id
///  - GET /user/info -> the account budget shared by all the user's keys
///  - GET /team/info -> team budget and per-member budgets
///  - a refused call -> {"error":{"type":"budget_exceeded","message":
///                      "Budget has been exceeded! TeamMember=...
///                       Current cost: 50.01, Max budget: 50.0"}}
///
/// The second can describe a *different, tighter* budget than the first.
public struct LiteLLMAdapter: UsageAdapter {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// One refresh. Typical figures:
    ///
    /// | call                              | time     | size          |
    /// |-----------------------------------|----------|---------------|
    /// | /key/info                         | ~0.7 s   | 1.5 KB        |
    /// | /team/{id}/members/me             | ~0.2 s   | 0.6 KB        |
    /// | /v2/user/info (personal keys)     | ~0.3 s   | 0.5 KB        |
    /// | old: /user/info                   | 0.6–2.2 s| 1.4–6.4 MB    |
    ///
    /// The light endpoints are newer LiteLLM additions. If a gateway doesn't
    /// have them (404/405) or refuses them, the old heavy path is used and
    /// remembered for the rest of the session.
    public func fetchUsage(baseURL: URL, apiKey: Redacted) async throws -> UsageReading {
        let keyInfo = try await getJSON(path: "key/info", baseURL: baseURL, apiKey: apiKey)
        var constraints = Self.constraints(fromKeyInfo: keyInfo)

        let info = keyInfo["info"] as? [String: Any]
        let userID = (info?["user_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let teamID = (info?["team_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        // Which budgets apply depends on the key's kind, matching how LiteLLM
        // enforces them:
        //  - personal key (no team): the account (user) budget applies.
        //  - team key: this member's budget applies (and the team pool, which
        //    the gateway reports by refusing the call when it runs out); the
        //    account budget is NOT enforced, so showing it would claim a key
        //    is exhausted while the gateway still serves it.
        let result: ScopeResult
        if let info, Self.constraints(fromBudgetLayers: info) != nil {
            // The gateway listed every budget that applies: nothing else to ask.
            result = ScopeResult()
        } else if let teamID {
            result = await teamBudgets(teamID: teamID, userID: userID, baseURL: baseURL, apiKey: apiKey)
        } else {
            result = await accountBudget(userID: userID, baseURL: baseURL, apiKey: apiKey)
        }
        constraints.append(contentsOf: result.constraints)

        return UsageReading(
            constraints: constraints,
            // LiteLLM tracks all spend and budgets in USD.
            currencyCode: "USD",
            fetchedAt: Date(),
            viewIsPartial: result.gap != nil,
            partialReason: result.gap,
            owner: KeyOwner(userID: userID, teamID: teamID,
                           keyCapped: constraints.contains { $0.scope == .key && $0.limit != nil })
        )
    }

    /// One call instead of two when the key's owner and team are already
    /// known: /team/{id}/members/me (or /v2/user/info for personal keys),
    /// skipping /key/info. Exhausted and deleted keys are still caught,
    /// because the gateway refuses every call from them.
    ///
    /// Falls back to the full check (with /key/info) when the light call
    /// can't answer: the key left that team (404 "not a member"), the
    /// endpoint is missing, or there's no account-level budget to read.
    public func fetchUsage(baseURL: URL, apiKey: Redacted, knownOwner: KeyOwner?) async throws -> UsageReading {
        if let knownOwner, let light = try await fetchLight(baseURL: baseURL, apiKey: apiKey, owner: knownOwner) {
            return light
        }
        return try await fetchUsage(baseURL: baseURL, apiKey: apiKey)
    }

    private func fetchLight(baseURL: URL, apiKey: Redacted, owner: KeyOwner) async throws -> UsageReading? {
        let gateway = baseURL.host ?? baseURL.absoluteString
        let user = owner.userID ?? "self"
        do {
            let found: [BudgetConstraint]?
            if let teamID = owner.teamID {
                let blockedGateway = await Self.readBlocked.contains("membersme@\(gateway)")
                let blockedUser = await Self.readBlocked.contains("membersme@\(gateway):\(user)")
                if blockedGateway || blockedUser { return nil }
                let path = "team/\(teamID)/members/me"
                found = Self.constraints(fromMembersMe: try await getJSON(path: path, baseURL: baseURL, apiKey: apiKey))
            } else {
                let blockedGateway = await Self.readBlocked.contains("v2user@\(gateway)")
                let blockedUser = await Self.readBlocked.contains("v2user@\(gateway):\(user)")
                if blockedGateway || blockedUser { return nil }
                let payload = try await getJSON(
                    path: "v2/user/info", baseURL: baseURL, apiKey: apiKey,
                    query: owner.userID.map { [URLQueryItem(name: "user_id", value: $0)] } ?? []
                )
                found = Self.constraints(fromUserInfoV2: payload, expectedUserID: owner.userID)
            }
            // No account-level budget here (or details missing): the key's own
            // cap is what limits it, which only /key/info reports.
            guard let found, !found.isEmpty else { return nil }
            return UsageReading(constraints: found, currencyCode: "USD", fetchedAt: Date(), owner: owner)
        } catch let error as ProviderError where Self.meansUnsupported(error) {
            return nil  // e.g. moved to another team, or a deleted key: the full check says which
        }
    }

    // MARK: - Light path

    /// Your budget from /team/{id}/members/me (only your own row).
    ///
    /// The shared team pool is deliberately not read: it only matters once
    /// the whole team runs out, and then the gateway refuses /key/info with
    /// "budget_exceeded … Team=", which already shows the key as exhausted.
    private func teamBudgets(teamID: String, userID: String?, baseURL: URL, apiKey: Redacted) async -> ScopeResult {
        let gateway = baseURL.host ?? baseURL.absoluteString
        let gatewayMemo = "membersme@\(gateway)"
        let userMemo = "membersme@\(gateway):\(userID ?? "self")"
        if await Self.readBlocked.contains(gatewayMemo) {
            return await teamConstraints(teamID: teamID, userID: userID, baseURL: baseURL, apiKey: apiKey)
        }
        if await Self.readBlocked.contains(userMemo) {
            return await teamConstraints(teamID: teamID, userID: userID, baseURL: baseURL, apiKey: apiKey)
        }
        let path = "team/\(teamID)/members/me"
        do {
            let me = try await getJSON(path: path, baseURL: baseURL, apiKey: apiKey)
            guard let member = Self.constraints(fromMembersMe: me) else {
                // A budget is referenced but its numbers weren't included.
                return await teamConstraints(teamID: teamID, userID: userID, baseURL: baseURL, apiKey: apiKey)
            }
            return ScopeResult(constraints: member)
        } catch let error as ProviderError where Self.meansUnsupported(error) {
            // Endpoint missing: the whole gateway uses the old path. Refused
            // or "not a member": only this user's keys do.
            await Self.readBlocked.insert(Self.endpointMissing(error) ? gatewayMemo : userMemo)
            return await teamConstraints(teamID: teamID, userID: userID, baseURL: baseURL, apiKey: apiKey)
        } catch {
            // Transient: keep the last known member budget (the coordinator
            // carries it forward) and say the view is partial.
            return ScopeResult(gap: Self.teamGapNote)
        }
    }

    /// The account budget for personal keys, from /v2/user/info (0.5 KB).
    private func accountBudget(userID: String?, baseURL: URL, apiKey: Redacted) async -> ScopeResult {
        let gateway = baseURL.host ?? baseURL.absoluteString
        let gatewayMemo = "v2user@\(gateway)"
        let userMemo = "v2user@\(gateway):\(userID ?? "self")"
        let gatewayBlocked = await Self.readBlocked.contains(gatewayMemo)
        let userBlocked = await Self.readBlocked.contains(userMemo)
        if gatewayBlocked || userBlocked {
            return await userConstraints(userID: userID, baseURL: baseURL, apiKey: apiKey)
        }
        do {
            let payload = try await getJSON(
                path: "v2/user/info", baseURL: baseURL, apiKey: apiKey,
                query: userID.map { [URLQueryItem(name: "user_id", value: $0)] } ?? []
            )
            if let found = Self.constraints(fromUserInfoV2: payload, expectedUserID: userID) {
                return ScopeResult(constraints: found)
            }
            return await userConstraints(userID: userID, baseURL: baseURL, apiKey: apiKey)
        } catch let error as ProviderError where Self.meansUnsupported(error) {
            await Self.readBlocked.insert(Self.endpointMissing(error) ? gatewayMemo : userMemo)
            return await userConstraints(userID: userID, baseURL: baseURL, apiKey: apiKey)
        } catch {
            return ScopeResult(gap: Self.userGapNote)
        }
    }

    /// 404/405: the gateway doesn't have the endpoint. 401/403: this key may
    /// not use it. Either way, use the old path for this session.
    public static func meansUnsupported(_ error: ProviderError) -> Bool {
        switch error {
        case .unauthorized, .forbidden: return true
        case .server(let status, _): return status == 404 || status == 405
        default: return false
        }
    }

    /// The route itself doesn't exist on this gateway (an older LiteLLM),
    /// as opposed to "you're not a member" or "not allowed", which LiteLLM
    /// also reports as 404/401/403 but only for some keys.
    public static func endpointMissing(_ error: ProviderError) -> Bool {
        guard case .server(let status, let message) = error else { return false }
        if status == 405 { return true }
        guard status == 404 else { return false }
        let body = (message ?? "").replacingOccurrences(of: " ", with: "")
        return body == #"{"detail":"NotFound"}"# || body.isEmpty
    }

    // MARK: - Keyless server check

    /// Whether `baseURL` is a LiteLLM gateway, asked WITHOUT the API key via
    /// its public `GET /health/liveliness` ("I'm alive!"). The form uses it
    /// before sending a key anywhere, so a half-typed or mistyped address
    /// (e.g. "…company.co" instead of "…company.com") never receives the key.
    /// Confirmed servers are remembered for the session.
    public static func isGateway(_ baseURL: URL, session: URLSession) async -> Bool {
        var root = baseURL
        if root.lastPathComponent == "v1" { root.deleteLastPathComponent() }
        let host = root.host ?? root.absoluteString
        if await confirmedGateways.contains(host) { return true }
        var confirmed = await answersLiveliness(root, session: session)
        if !confirmed { confirmed = await answersHealthOK(root, session: session) }
        guard confirmed else { return false }
        await confirmedGateways.insert(host)
        return true
    }

    /// Standard LiteLLM: `GET /health/liveliness` → 200 "I'm alive!".
    private static func answersLiveliness(_ root: URL, session: URLSession) async -> Bool {
        guard let (data, response) = try? await session.data(for: keylessRequest(root, "health/liveliness"), delegate: NoRedirects()),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return false }
        return String(decoding: data.prefix(200), as: UTF8.self).localizedCaseInsensitiveContains("alive")
    }

    /// Gateways behind an extra auth layer, without the liveliness route:
    /// `GET /health` → 200 `{"status":"ok", ...}` with no key.
    private static func answersHealthOK(_ root: URL, session: URLSession) async -> Bool {
        guard let (data, response) = try? await session.data(for: keylessRequest(root, "health"), delegate: NoRedirects()),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data.prefix(4096)) as? [String: Any],
              let status = json["status"] as? String
        else { return false }
        return status.lowercased() == "ok"
    }

    private static func keylessRequest(_ root: URL, _ path: String) -> URLRequest {
        var request = URLRequest(url: root.appendingPathComponent(path))
        request.timeoutInterval = 6
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }

    static let confirmedGateways = BlockedScopes()  // same set-of-strings actor

    // MARK: - Heavy fallback path

    private struct ScopeResult: Sendable {
        var constraints: [BudgetConstraint] = []
        /// Set when this scope exists but could not be read.
        var gap: String?
    }

    /// The account budget shared by every key the user owns.
    ///
    /// Asks for the key's owner by id when /key/info named one. Without an
    /// id, LiteLLM answers /user/info about the calling key's own user, so
    /// the bare call is the fallback and also covers gateways that omit
    /// user_id from /key/info.
    private func userConstraints(userID: String?, baseURL: URL, apiKey: Redacted) async -> ScopeResult {
        let memo = "user@\(baseURL.host ?? baseURL.absoluteString):\(userID ?? "self")"
        if await Self.readBlocked.contains(memo) { return ScopeResult(gap: Self.userGapNote) }
        // A key with no user on a gateway without /user/info (e.g. one that
        // only offers /key/info): the key's own cap is all there is.
        let missingMemo = "userinfo@\(baseURL.host ?? baseURL.absoluteString)"
        if userID == nil, await Self.readBlocked.contains(missingMemo) { return ScopeResult() }

        var attempts: [[URLQueryItem]] = []
        if let userID { attempts.append([URLQueryItem(name: "user_id", value: userID)]) }
        attempts.append([])

        var refused = false
        for query in attempts {
            do {
                let payload = try await getJSON(
                    path: "user/info", baseURL: baseURL, apiKey: apiKey, query: query, lean: LeanUserInfo.self
                )
                let found = Self.constraints(fromUserInfo: payload, expectedUserID: userID)
                // An empty answer means "no account budget set", which is fine.
                // A user record that belongs to someone else is not trusted.
                if let found { return ScopeResult(constraints: found) }
            } catch ProviderError.unauthorized, ProviderError.forbidden {
                refused = true
            } catch let error as ProviderError where userID == nil && !refused && Self.endpointMissing(error) {
                await Self.readBlocked.insert(missingMemo)
                return ScopeResult()
            } catch {
                // Transient: report the gap for this refresh only.
                return ScopeResult(gap: Self.userGapNote)
            }
        }
        if refused { await Self.readBlocked.insert(memo) }
        // No user at all on this key (e.g. an admin-issued service key) is
        // not a gap: there is no account budget to miss.
        return userID == nil && !refused ? ScopeResult() : ScopeResult(gap: Self.userGapNote)
    }

    /// The team's overall budget and, more often binding, this member's
    /// share of it.
    private func teamConstraints(
        teamID: String?, userID: String?, baseURL: URL, apiKey: Redacted
    ) async -> ScopeResult {
        guard let teamID else { return ScopeResult() }
        let gateway = baseURL.host ?? baseURL.absoluteString

        // /user/info first: it carries this team's budget and only the
        // caller's own membership. Both endpoints embed every key in the team
        // (megabytes on large teams), so the gain is modest; /team/info is the
        // fallback.
        if let userID, await !Self.readBlocked.contains("user@\(gateway):\(userID)") {
            if let payload = try? await getJSON(
                path: "user/info", baseURL: baseURL, apiKey: apiKey,
                query: [URLQueryItem(name: "user_id", value: userID)], lean: LeanUserInfo.self
            ), let found = Self.constraints(fromUserInfoTeams: payload, teamID: teamID, memberID: userID) {
                return ScopeResult(constraints: found)
            }
        }

        let memo = "team@\(gateway):\(teamID)"
        if await Self.readBlocked.contains(memo) { return ScopeResult(gap: Self.teamGapNote) }
        do {
            let payload = try await getJSON(
                path: "team/info", baseURL: baseURL, apiKey: apiKey,
                query: [URLQueryItem(name: "team_id", value: teamID)], lean: LeanTeamInfo.self
            )
            var found = Self.constraints(fromTeamInfo: payload)
            if let userID {
                found.append(contentsOf: Self.constraints(fromTeamInfo: payload, memberID: userID))
            }
            return ScopeResult(constraints: found)
        } catch ProviderError.unauthorized, ProviderError.forbidden {
            // A non-admin key being refused here is normal; stop paying for
            // the round trip every refresh.
            await Self.readBlocked.insert(memo)
            return ScopeResult(gap: Self.teamGapNote)
        } catch {
            return ScopeResult(gap: Self.teamGapNote)
        }
    }

    static let userGapNote = "KeySpend can't see your account budget with this key, so "
        + "this may show the key's budget only."
    static let teamGapNote = "KeySpend can't see your team's limits with this key, so a "
        + "lower team limit may still apply."

    /// Scopes this key has already been refused on. Process-lifetime only:
    /// permissions can change, and a relaunch re-checks.
    static let readBlocked = BlockedScopes()

    actor BlockedScopes {
        private var ids: Set<String> = []
        func contains(_ id: String) -> Bool { ids.contains(id) }
        func insert(_ id: String) { ids.insert(id) }
    }

    // MARK: - Parsing

    public static func constraints(fromKeyInfo payload: [String: Any]) -> [BudgetConstraint] {
        guard let info = payload["info"] as? [String: Any] else { return [] }
        // Gateways that send a list of budget layers say exactly which apply
        // (their top-level max_budget is the binding layer, not the key's).
        if let layers = constraints(fromBudgetLayers: info) { return layers }
        let spend = number(info["spend"]) ?? 0
        let maxBudget = number(info["max_budget"])
        guard maxBudget != nil || info["budget_duration"] is String else { return [] }
        let reported = ISODate.parse(info["budget_reset_at"] as? String)
        let estimated = reported == nil ? estimatedReset(periodStart: info["budget_period_start"]) : nil
        return [BudgetConstraint(
            scope: .key,
            spent: spend,
            limit: maxBudget,
            resetsAt: reported ?? estimated,
            periodLabel: info["budget_duration"] as? String,
            resetIsEstimate: estimated != nil
        )]
    }

    /// Some gateways add `info.metadata.<name>.layers`: one entry per budget
    /// that applies, e.g. `{"scope":"personal","budget_usd":"100.00",
    /// "spent_usd":"99.58","period_start":"2026-12-01T00:00:00Z"}`. Nil when
    /// the gateway doesn't send them; a layer without a budget is no limit.
    public static func constraints(fromBudgetLayers info: [String: Any]) -> [BudgetConstraint]? {
        guard let metadata = info["metadata"] as? [String: Any],
              let layers = metadata.sorted(by: { $0.key < $1.key })
                .compactMap({ ($0.value as? [String: Any])?["layers"] as? [[String: Any]] })
                .first(where: { $0.contains { $0["budget_usd"] != nil } })
        else { return nil }
        return layers.compactMap { layer in
            guard let limit = number(layer["budget_usd"]) else { return nil }
            let scope: ConstraintScope
            switch (layer["scope"] as? String)?.lowercased() {
            case "key": scope = .key
            case "personal", "user": scope = .user
            case "tenant", "team": scope = .team
            default: scope = .unknown
            }
            let estimated = estimatedReset(periodStart: layer["period_start"])
            return BudgetConstraint(
                scope: scope, spent: number(layer["spent_usd"]) ?? 0, limit: limit,
                resetsAt: estimated, resetIsEstimate: estimated != nil
            )
        }
    }

    /// The next reset, assumed monthly, when a budget period started on the
    /// 1st at 00:00 UTC (LiteLLM's monthly reset): the 1st of the next month.
    /// Nil for any other start (the period length is unknown) or when that
    /// date has already passed.
    public static func estimatedReset(periodStart: Any?, now: Date = Date()) -> Date? {
        guard let start = ISODate.parse(periodStart as? String) else { return nil }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let parts = utc.dateComponents([.day, .hour, .minute, .second], from: start)
        guard parts.day == 1, parts.hour == 0, parts.minute == 0, parts.second == 0,
              let next = utc.date(byAdding: .month, value: 1, to: start), next > now
        else { return nil }
        return next
    }

    public static func constraints(fromTeamInfo payload: [String: Any]) -> [BudgetConstraint] {
        let info = (payload["team_info"] as? [String: Any]) ?? payload
        guard let maxBudget = number(info["max_budget"]) else { return [] }
        return [BudgetConstraint(
            scope: .team,
            spent: number(info["spend"]) ?? 0,
            limit: maxBudget,
            resetsAt: ISODate.parse(info["budget_reset_at"] as? String),
            periodLabel: info["budget_duration"] as? String
        )]
    }

    /// This member's budget inside the team. LiteLLM keeps it in
    /// `team_memberships[].litellm_budget_table`, with the member's own spend
    /// alongside; older gateways put it at the top level of team_info.
    public static func constraints(
        fromTeamInfo payload: [String: Any], memberID: String
    ) -> [BudgetConstraint] {
        let memberships = (payload["team_memberships"] as? [[String: Any]])
            ?? ((payload["team_info"] as? [String: Any])?["team_memberships"] as? [[String: Any]])
            ?? []
        guard let membership = memberships.first(where: { ($0["user_id"] as? String) == memberID })
        else { return [] }
        // A member without their own budget row falls under the team's
        // default member budget, when the team has one.
        let teamDefault = (payload["team_info"] as? [String: Any])?["team_member_budget_table"] as? [String: Any]
        let budget = (membership["litellm_budget_table"] as? [String: Any])
            ?? teamDefault
            ?? membership
        guard let maxBudget = number(budget["max_budget"]) else { return [] }
        return [BudgetConstraint(
            scope: .teamMember,
            spent: number(membership["spend"]) ?? 0,
            limit: maxBudget,
            resetsAt: ISODate.parse(budget["budget_reset_at"] as? String),
            periodLabel: budget["budget_duration"] as? String
        )]
    }

    /// Team and member budgets as embedded in /user/info's `teams` list.
    ///
    /// Returns nil when this payload can't answer for the team — the team
    /// isn't listed, or the membership points at a budget whose details are
    /// missing — so the caller falls back to /team/info rather than guess.
    public static func constraints(
        fromUserInfoTeams payload: [String: Any], teamID: String, memberID: String
    ) -> [BudgetConstraint]? {
        guard let teams = payload["teams"] as? [[String: Any]],
              let team = teams.first(where: { ($0["team_id"] as? String) == teamID })
        else { return nil }

        var found = constraints(fromTeamInfo: team)
        let memberships = (team["team_memberships"] as? [[String: Any]]) ?? []
        let mine = memberships.first { ($0["user_id"] as? String) == memberID }
            ?? (memberships.count == 1 ? memberships.first : nil)
        if let mine {
            if let budget = mine["litellm_budget_table"] as? [String: Any] {
                if let maxBudget = number(budget["max_budget"]) {
                    found.append(BudgetConstraint(
                        scope: .teamMember,
                        spent: number(mine["spend"]) ?? 0,
                        limit: maxBudget,
                        resetsAt: ISODate.parse(budget["budget_reset_at"] as? String),
                        periodLabel: budget["budget_duration"] as? String
                    ))
                }
            } else if let budgetID = mine["budget_id"] as? String, !budgetID.isEmpty {
                return nil  // A budget exists but its numbers aren't here.
            }
        }
        return found
    }

    /// Your budget from GET /team/{id}/members/me.
    ///
    /// Returns [] when you have no member budget in this team, and nil when a
    /// budget is referenced but its details are missing (caller falls back).
    public static func constraints(fromMembersMe payload: [String: Any]) -> [BudgetConstraint]? {
        if let budget = payload["litellm_budget_table"] as? [String: Any] {
            guard let maxBudget = number(budget["max_budget"]) else { return [] }
            return [BudgetConstraint(
                scope: .teamMember,
                spent: number(payload["spend"]) ?? 0,
                limit: maxBudget,
                resetsAt: ISODate.parse(budget["budget_reset_at"] as? String),
                periodLabel: budget["budget_duration"] as? String
            )]
        }
        if let id = payload["budget_id"] as? String, !id.isEmpty { return nil }
        return []
    }

    /// The account budget from GET /v2/user/info (the user row only).
    /// Nil when the record isn't about the expected user.
    public static func constraints(
        fromUserInfoV2 payload: [String: Any], expectedUserID: String?
    ) -> [BudgetConstraint]? {
        if let expectedUserID, let reported = payload["user_id"] as? String, reported != expectedUserID {
            return nil
        }
        let maxBudget = number(payload["max_budget"])
        guard maxBudget != nil || payload["budget_duration"] is String else { return [] }
        return [BudgetConstraint(
            scope: .user,
            spent: number(payload["spend"]) ?? 0,
            limit: maxBudget,
            resetsAt: ISODate.parse(payload["budget_reset_at"] as? String),
            periodLabel: payload["budget_duration"] as? String
        )]
    }

    /// The account (user) budget from /user/info.
    ///
    /// Returns nil when the payload is not about the expected user, so a
    /// gateway answering with someone else's record is never shown as yours.
    /// Returns [] when the user simply has no budget set. When the user record
    /// carries no spend, it is summed from the user's keys.
    public static func constraints(
        fromUserInfo payload: [String: Any], expectedUserID: String?
    ) -> [BudgetConstraint]? {
        guard let info = payload["user_info"] as? [String: Any] else {
            // Known user with no DB row yet: no account budget exists.
            return payload["user_id"] != nil ? [] : nil
        }
        let reportedID = (info["user_id"] as? String) ?? (payload["user_id"] as? String)
        if let expectedUserID, let reportedID, reportedID != expectedUserID { return nil }

        let keySpend = (payload["keys"] as? [[String: Any]])?
            .compactMap { number($0["spend"]) }
            .reduce(0, +)
        let spend = number(info["spend"]) ?? keySpend ?? 0
        let maxBudget = number(info["max_budget"])
        guard maxBudget != nil || info["budget_duration"] is String else { return [] }
        return [BudgetConstraint(
            scope: .user,
            spent: spend,
            limit: maxBudget,
            resetsAt: ISODate.parse(info["budget_reset_at"] as? String),
            periodLabel: info["budget_duration"] as? String
        )]
    }

    /// JSON numbers arrive as NSNumber, sometimes as strings on older builds.
    static func number(_ value: Any?) -> Double? {
        let number: Double? = switch value {
        case let n as NSNumber: n.doubleValue
        case let s as String: Double(s)
        default: nil
        }
        // "NaN" or "inf" is no amount, and can't be saved as JSON.
        return number.flatMap { $0.isFinite ? $0 : nil }
    }

    /// Recognises a refusal and pulls the numbers out of the message.
    ///
    /// LiteLLM's status code for this is deployment-configurable (429 or 422),
    /// so the structured `type` field is what we trust, not the status.
    public static func budgetRefusal(
        from data: Data, status: Int
    ) -> (scope: ConstraintScope, spent: Double?, limit: Double?)? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        let error = (root["error"] as? [String: Any]) ?? root
        let type = (error["type"] as? String)?.lowercased() ?? ""
        let message = (error["message"] as? String) ?? (root["detail"] as? String) ?? ""

        let looksLikeBudget = type == "budget_exceeded"
            || message.localizedCaseInsensitiveContains("budget has been exceeded")
            || message.localizedCaseInsensitiveContains("exceededtokenbudget")
            || message.localizedCaseInsensitiveContains("crossed spend within team")
        guard looksLikeBudget else { return nil }

        return (
            scope: scope(inMessage: message),
            spent: number(after: ["current cost:", "current spend for token:"], in: message),
            limit: number(after: ["max budget:", "max budget for token:"], in: message)
        )
    }

    /// Order matters: "TeamMember=" must be tested before "Team=".
    public static func scope(inMessage message: String) -> ConstraintScope {
        let lowered = message.lowercased()
        if lowered.contains("teammember=") || lowered.contains("within team") { return .teamMember }
        if lowered.contains("team=") { return .team }
        if lowered.contains("user=") { return .user }
        if lowered.contains("token") || lowered.contains("key=") { return .key }
        return .unknown
    }

    public static func number(after labels: [String], in message: String) -> Double? {
        let lowered = message.lowercased()
        for label in labels {
            guard let range = lowered.range(of: label) else { continue }
            let tail = message[range.upperBound...]
            let token = tail
                .trimmingCharacters(in: .whitespaces)
                .prefix { "0123456789.eE+-".contains($0) }
            // Trailing separators ("50.0," / "3.5e-06;") must not poison the parse.
            if let value = Double(token.trimmingCharacters(in: CharacterSet(charactersIn: ",;"))) {
                return value
            }
        }
        return nil
    }

    // MARK: - Transport

    /// Lean decoders, public for tests: same result shape as a full parse
    /// of the fields KeySpend reads.
    public static func leanUserInfo(_ data: Data) -> [String: Any]? { decodeLean(LeanUserInfo.self, from: data) }
    public static func leanTeamInfo(_ data: Data) -> [String: Any]? { decodeLean(LeanTeamInfo.self, from: data) }

    private static func decodeLean<T: LeanPayload>(_ type: T.Type, from data: Data) -> [String: Any]? {
        (try? JSONDecoder().decode(type, from: data))?.dictionary
    }

    /// The URL of a management call, public for tests. Tolerates a base URL
    /// saved with or without the /v1 suffix: management endpoints live at the
    /// root, so /v1 is stripped before appending.
    ///
    /// URLComponents leaves "+" unencoded in query values, and servers read
    /// it as a space, so a user id like "a+b@x.com" would arrive as
    /// "a b@x.com". It is encoded by hand.
    public static func endpoint(baseURL: URL, path: String, query: [URLQueryItem] = []) -> URL? {
        var root = baseURL
        if root.lastPathComponent == "v1" { root.deleteLastPathComponent() }

        guard var components = URLComponents(
            url: root.appendingPathComponent(path), resolvingAgainstBaseURL: false
        ) else { return nil }
        if !query.isEmpty {
            components.queryItems = query
            components.percentEncodedQuery = components.percentEncodedQuery?
                .replacingOccurrences(of: "+", with: "%2B")
        }
        return components.url
    }

    private func getJSON(
        path: String,
        baseURL: URL,
        apiKey: Redacted,
        query: [URLQueryItem] = [],
        lean: (any LeanPayload.Type)? = nil
    ) async throws -> [String: Any] {
        guard let url = Self.endpoint(baseURL: baseURL, path: path, query: query) else {
            throw ProviderError.badBaseURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // The only place the secret is revealed. Never logged, never in a URL.
        request.setValue("Bearer \(apiKey.reveal())", forHTTPHeaderField: "Authorization")

        let data: Data
        let response: URLResponse
        let started = Date()
        do {
            (data, response) = try await session.data(for: request, delegate: NoRedirects())
        } catch {
            throw ProviderError.network(error.localizedDescription)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        DebugDump.write(
            path: path, status: status, response: response, body: data, hiding: apiKey,
            elapsed: Date().timeIntervalSince(started)
        )
        switch status {
        case 200...299:
            // Big replies: decode just the fields we use. Anything unexpected
            // falls back to the full parse below rather than failing.
            if let lean, let slim = Self.decodeLean(lean, from: data) { return slim }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ProviderError.decoding("Response wasn't JSON.")
            }
            return json
        case 300..<400:
            throw ProviderError.redirected
        case 400..<600 where Self.budgetRefusal(from: data, status: status) != nil:
            // LiteLLM refuses even management calls once a budget is spent,
            // usually as 429 — which is not a rate limit.
            let refusal = Self.budgetRefusal(from: data, status: status)!
            throw ProviderError.budgetExceeded(
                scope: refusal.scope, spent: refusal.spent, limit: refusal.limit
            )
        case 401:
            throw ProviderError.unauthorized
        case 403:
            throw ProviderError.forbidden
        case 429:
            throw ProviderError.rateLimited(retryAfter: nil)
        default:
            let body = String(data: data.prefix(400), encoding: .utf8)
            throw ProviderError.server(status: status, message: body.map { Sanitizer.clean($0, hiding: apiKey) })
        }
    }
}
