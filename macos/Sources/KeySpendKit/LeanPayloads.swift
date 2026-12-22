import Foundation

/// Minimal shapes of the two large LiteLLM replies.
///
/// /user/info and /team/info embed every key in the team (thousands of
/// entries, megabytes) although KeySpend needs a dozen fields. Decoding only
/// these fields avoids building a dictionary for every key, which is where
/// most of a refresh's memory spike came from. Each type converts back to the
/// `[String: Any]` the parsers in `LiteLLMAdapter` already understand, so the
/// parsing rules live in one place.
protocol LeanPayload: Decodable {
    var dictionary: [String: Any] { get }
}

/// A number LiteLLM may send as a JSON number or, on older builds, a string.
struct FlexNumber: Decodable {
    let value: Double?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { value = nil }
        else if let d = try? container.decode(Double.self) { value = d }
        else if let s = try? container.decode(String.self) { value = Double(s) }
        else { value = nil }
    }
}

private extension Dictionary where Key == String, Value == Any {
    mutating func set(_ key: String, _ value: Any?) {
        if let value { self[key] = value }
    }
    mutating func set(_ key: String, _ number: FlexNumber?) {
        if let v = number?.value { self[key] = NSNumber(value: v) }
    }
}

struct LeanBudget: Decodable {
    let max_budget: FlexNumber?
    let budget_reset_at: String?
    let budget_duration: String?

    var dictionary: [String: Any] {
        var d: [String: Any] = [:]
        d.set("max_budget", max_budget)
        d.set("budget_reset_at", budget_reset_at)
        d.set("budget_duration", budget_duration)
        return d
    }
}

struct LeanMembership: Decodable {
    let user_id: String?
    let team_id: String?
    let spend: FlexNumber?
    let budget_id: String?
    let litellm_budget_table: LeanBudget?

    var dictionary: [String: Any] {
        var d: [String: Any] = [:]
        d.set("user_id", user_id)
        d.set("team_id", team_id)
        d.set("spend", spend)
        d.set("budget_id", budget_id)
        d.set("litellm_budget_table", litellm_budget_table?.dictionary)
        return d
    }
}

struct LeanTeam: Decodable {
    let team_id: String?
    let max_budget: FlexNumber?
    let spend: FlexNumber?
    let budget_reset_at: String?
    let budget_duration: String?
    let team_member_budget_table: LeanBudget?
    let team_memberships: [LeanMembership]?

    var dictionary: [String: Any] {
        var d: [String: Any] = [:]
        d.set("team_id", team_id)
        d.set("max_budget", max_budget)
        d.set("spend", spend)
        d.set("budget_reset_at", budget_reset_at)
        d.set("budget_duration", budget_duration)
        d.set("team_member_budget_table", team_member_budget_table?.dictionary)
        d.set("team_memberships", team_memberships?.map(\.dictionary))
        return d
    }
}

struct LeanUserRecord: Decodable {
    let user_id: String?
    let spend: FlexNumber?
    let max_budget: FlexNumber?
    let budget_reset_at: String?
    let budget_duration: String?

    var dictionary: [String: Any] {
        var d: [String: Any] = [:]
        d.set("user_id", user_id)
        d.set("spend", spend)
        d.set("max_budget", max_budget)
        d.set("budget_reset_at", budget_reset_at)
        d.set("budget_duration", budget_duration)
        return d
    }
}

struct LeanKeySpend: Decodable {
    let spend: FlexNumber?
}

/// GET /user/info
struct LeanUserInfo: LeanPayload {
    let user_id: String?
    let user_info: LeanUserRecord?
    let teams: [LeanTeam]?
    let keys: [LeanKeySpend]?

    var dictionary: [String: Any] {
        var d: [String: Any] = [:]
        d.set("user_id", user_id)
        d.set("user_info", user_info?.dictionary)
        d.set("teams", teams?.map(\.dictionary))
        d.set("keys", keys?.map { k -> [String: Any] in
            var e: [String: Any] = [:]
            e.set("spend", k.spend)
            return e
        })
        return d
    }
}

/// GET /team/info
struct LeanTeamInfo: LeanPayload {
    let team_id: String?
    let team_info: LeanTeam?
    let team_memberships: [LeanMembership]?

    var dictionary: [String: Any] {
        var d: [String: Any] = [:]
        d.set("team_id", team_id)
        d.set("team_info", team_info?.dictionary)
        d.set("team_memberships", team_memberships?.map(\.dictionary))
        return d
    }
}
