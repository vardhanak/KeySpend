import Foundation
import AppKit
import Security
import KeySpendKit

// Fixtures follow the shape of real gateway responses (values anonymised):
// a /key/info body, and a refusal where the binding budget is NOT the key's.

let keyInfoJSON = """
{"key":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
"info":{"key_name":"sk-...abcd","spend":0.0,"user_id":"someone@example.com",
"team_id":"team-a","tpm_limit":null,"rpm_limit":null,
"max_budget":100.0,"budget_duration":"30d",
"budget_reset_at":"2026-11-01T00:00:00+00:00",
"created_at":"2026-10-16T10:00:27.763000+00:00","status":"active"}}
"""

let refusalJSON = """
{"error":{"message":"Budget has been exceeded! TeamMember=someone@example.com:team-b \
Current cost: 51.75, Max budget: 50.0","type":"budget_exceeded","param":null,"code":"429"}}
"""

func object(_ text: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
}

let t = await Harness()

// MARK: /key/info

await t.group("key/info parsing")
let keyConstraints = LiteLLMAdapter.constraints(fromKeyInfo: object(keyInfoJSON))
await t.equal("one constraint found", keyConstraints.count, 1)
if let c = keyConstraints.first {
    await t.equal("scope is key", c.scope, .key)
    await t.equal("limit is 100", c.limit, Double(100))
    await t.equal("spent is 0", c.spent, Double(0))
    await t.equal("remaining is 100", c.remaining, Double(100))
    await t.equal("period is 30d", c.periodLabel, "30d")
    await t.check("reset date parsed", c.resetsAt != nil)
    await t.check("not exhausted", !c.isExhausted)
}
await t.check(
    "key with no budget fields yields nothing",
    LiteLLMAdapter.constraints(
        fromKeyInfo: object(#"{"info":{"key_name":"sk-x","spend":12.0}}"#)
    ).isEmpty
)

// MARK: /user/info and team members

await t.group("account and team-member budgets")
let userInfoJSON = """
{"user_id":"someone@example.com",
"user_info":{"user_id":"someone@example.com","spend":43.25,"max_budget":100.0,
"budget_duration":"30d","budget_reset_at":"2026-11-01T00:00:00+00:00"},
"keys":[{"spend":40.0},{"spend":3.25}],"teams":[]}
"""
let account = LiteLLMAdapter.constraints(
    fromUserInfo: object(userInfoJSON), expectedUserID: "someone@example.com"
)
await t.equal("one account constraint", account?.count, 1)
await t.equal("scope is user", account?.first?.scope, .user)
await t.close("account spend is the user's, not the key's", account?.first?.spent, 43.25, tolerance: 1e-9)
await t.check("account reset parsed", account?.first?.resetsAt != nil)
await t.check(
    "someone else's record is rejected",
    LiteLLMAdapter.constraints(fromUserInfo: object(userInfoJSON), expectedUserID: "other@example.com") == nil
)
let noSpendJSON = """
{"user_id":"u1","user_info":{"user_id":"u1","max_budget":100},"keys":[{"spend":40},{"spend":3.5}]}
"""
await t.close(
    "spend summed from keys when user spend is missing",
    LiteLLMAdapter.constraints(fromUserInfo: object(noSpendJSON), expectedUserID: "u1")?.first?.spent,
    43.5, tolerance: 1e-9
)
await t.equal(
    "no account budget yields empty, not nil",
    LiteLLMAdapter.constraints(
        fromUserInfo: object(#"{"user_id":"u1","user_info":{"user_id":"u1","spend":5}}"#),
        expectedUserID: "u1"
    )?.count,
    0
)

let teamInfoJSON = """
{"team_id":"team-a","team_info":{"team_id":"team-a","spend":900,"max_budget":null},
"team_memberships":[
 {"user_id":"other@example.com","spend":10,"litellm_budget_table":{"max_budget":50}},
 {"user_id":"someone@example.com","spend":43.25,"litellm_budget_table":{"max_budget":50,
  "budget_reset_at":"2026-11-01T00:00:00+00:00","budget_duration":"30d"}}]}
"""
await t.equal("unlimited team yields no team constraint",
              LiteLLMAdapter.constraints(fromTeamInfo: object(teamInfoJSON)).count, 0)
let member = LiteLLMAdapter.constraints(fromTeamInfo: object(teamInfoJSON), memberID: "someone@example.com")
await t.equal("member budget found", member.first?.scope, .teamMember)
await t.equal("member limit is 50", member.first?.limit, Double(50))
await t.close("member spend is own spend", member.first?.spent, 43.25, tolerance: 1e-9)

let fresh = UsageReading(
    constraints: [BudgetConstraint(scope: .key, spent: 0, limit: 100)] + (account ?? []) + member,
    currencyCode: nil, fetchedAt: Date()
)
// The case from the field: a brand-new key says 100 left; the member budget doesn't.
await t.equal("fresh key does not hide account spend", fresh.binding?.scope, .teamMember)
await t.close("remaining reflects real spend", fresh.binding?.remaining, 6.75, tolerance: 1e-9)

// MARK: Refusals

await t.group("budget refusal parsing")
if let refusal = LiteLLMAdapter.budgetRefusal(from: Data(refusalJSON.utf8), status: 429) {
    // "TeamMember=" must win over the substring "Team=".
    await t.equal("scope is teamMember, not team", refusal.scope, .teamMember)
    await t.equal("limit is 50", refusal.limit, Double(50))
    await t.check("spent exceeds limit", (refusal.spent ?? 0) > 50.0)
} else {
    await t.check("refusal recognised", false)
}

let sciBody = """
{"detail":"Authentication Error, ExceededTokenBudget: Current spend for token: 7.2e-05; \
Max Budget for Token: 2e-07"}
"""
if let sci = LiteLLMAdapter.budgetRefusal(from: Data(sciBody.utf8), status: 401) {
    await t.equal("token-budget refusal is key scoped", sci.scope, .key)
    await t.close("scientific notation spend", sci.spent, 7.2e-05, tolerance: 1e-12)
    await t.close("trailing semicolon survived", sci.limit, 2e-07, tolerance: 1e-14)
} else {
    await t.check("ExceededTokenBudget recognised", false)
}

// Status code for a refusal is deployment-configurable, so we key on `type`.
await t.equal(
    "422 refusal still recognised",
    LiteLLMAdapter.budgetRefusal(
        from: Data(#"{"error":{"message":"Budget has been exceeded! Team=x Current cost: 3.0, Max budget: 1.0","type":"budget_exceeded"}}"#.utf8),
        status: 422
    )?.scope,
    .team
)
await t.check(
    "plain rate limit is not a budget refusal",
    LiteLLMAdapter.budgetRefusal(
        from: Data(#"{"error":{"message":"Rate limit reached","type":"rate_limit_error"}}"#.utf8),
        status: 429
    ) == nil
)
await t.check(
    "garbage body does not crash",
    LiteLLMAdapter.budgetRefusal(from: Data("not json".utf8), status: 500) == nil
)

// MARK: Binding constraint

await t.group("binding constraint")
let mixed = UsageReading(
    constraints: [
        BudgetConstraint(scope: .key, spent: 0, limit: 100),
        BudgetConstraint(scope: .teamMember, spent: 51.75, limit: 50),
    ],
    currencyCode: nil,
    fetchedAt: Date()
)
// The case the whole app hinges on: key says 100 left, team member says none.
await t.equal("tightest constraint wins", mixed.binding?.scope, .teamMember)
await t.check("binding is exhausted", mixed.binding?.isExhausted == true)

let unlimited = UsageReading(
    constraints: [
        BudgetConstraint(scope: .team, spent: 999, limit: nil),
        BudgetConstraint(scope: .key, spent: 10, limit: 100),
    ],
    currencyCode: nil,
    fetchedAt: Date()
)
await t.equal("unlimited scope never binds", unlimited.binding?.scope, .key)
await t.check(
    "unlimited remaining is nil, not zero",
    BudgetConstraint(scope: .team, spent: 999, limit: nil).remaining == nil
)
let overspent = BudgetConstraint(scope: .teamMember, spent: 51.75, limit: 50)
await t.equal("remaining clamps at zero", overspent.remaining, Double(0))
await t.equal("fraction clamps at one", overspent.fractionUsed, Double(1))

// MARK: Privacy

await t.group("privacy")
let dirty = "Budget exceeded for jane.doe@example.com using sk-test-AbCdEf123456"
let clean = Sanitizer.clean(dirty)
await t.check("email stripped", !clean.contains("@example.com"))
await t.check("key stripped", !clean.contains("AbCdEf"))
let hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
await t.check("long hex hash stripped", !Sanitizer.clean("key \(hash)").contains(hash))

let secret = Redacted("sk-super-secret-value")
await t.equal("interpolation hides value", "\(secret)", "<redacted>")
await t.equal("describing hides value", String(describing: secret), "<redacted>")
await t.equal("reflecting hides value", String(reflecting: secret), "<redacted>")
await t.equal("reveal still works", secret.reveal(), "sk-super-secret-value")
await t.check(
    "error display text is sanitised",
    !ProviderError.server(status: 500, message: "failed for a.b@c.com")
        .displayMessage.contains("a.b@c.com")
)

// MARK: Dates, URLs, formatting

await t.group("dates, URLs, formatting")
await t.check("microsecond offset parses", ISODate.parse("2026-10-16T10:00:27.763000+00:00") != nil)
await t.check("plain offset parses", ISODate.parse("2026-11-01T00:00:00+00:00") != nil)
await t.check("zulu parses", ISODate.parse("2026-11-01T00:00:00Z") != nil)
await t.check("nil stays nil", ISODate.parse(nil) == nil)
await t.check("junk stays nil", ISODate.parse("not a date") == nil)

var httpRejected = false
do { _ = try Provider(displayName: "Bad", baseURL: "http://example.com/v1").validatedBaseURL() }
catch { httpRejected = (error as? ProviderError) == .insecureBaseURL }
await t.check("plain http is rejected", httpRejected)

var httpsAccepted = false
do {
    _ = try Provider(displayName: "Good", baseURL: "https://example.com/v1").validatedBaseURL()
    httpsAccepted = true
} catch { httpsAccepted = false }
await t.check("https is accepted", httpsAccepted)

var blankRejected = false
do { _ = try Provider(displayName: "Empty", baseURL: "  ").validatedBaseURL() }
catch { blankRejected = true }
await t.check("blank URL is rejected", blankRejected)

let now = Date()
await t.equal("fresh reads as just now", Formatting.age(since: now, now: now), "just now")
await t.equal("two minutes", Formatting.age(since: now.addingTimeInterval(-120), now: now), "2m ago")
await t.equal("two hours", Formatting.age(since: now.addingTimeInterval(-7200), now: now), "2h ago")
await t.equal(
    "unknown reset is stated, not guessed",
    Formatting.resetDescription(nil), "Reset date not reported"
)

// MARK: Reply shapes of gateways in use

await t.group("gateway reply shapes")

// A member with no budget row of their own inherits the team default.
let teamDefaultJSON = """
{"team_id":"team-a","team_info":{"team_id":"team-a","spend":1234.56,"max_budget":20000,
"team_member_budget_table":{"max_budget":100,"budget_duration":"1mo","budget_reset_at":"2026-11-01T00:00:00Z"}},
"team_memberships":[{"user_id":"someone@example.com","spend":41.25,"litellm_budget_table":null}]}
"""
let inherited = LiteLLMAdapter.constraints(fromTeamInfo: object(teamDefaultJSON), memberID: "someone@example.com")
await t.equal("member inherits team default budget", inherited.first?.limit, Double(100))
await t.close("inherited budget uses member's spend", inherited.first?.spent, 41.25, tolerance: 1e-9)
await t.check("inherited reset parsed", inherited.first?.resetsAt != nil)

// No member budget anywhere: no member constraint, rather than a made-up one.
let freeTeamJSON = """
{"team_id":"team-free","team_info":{"team_id":"team-free","spend":0,"max_budget":1000,
"team_member_budget_table":null},
"team_memberships":[{"user_id":"someone@example.com","spend":0,"litellm_budget_table":null}]}
"""
await t.equal("no member budget means no member constraint",
              LiteLLMAdapter.constraints(fromTeamInfo: object(freeTeamJSON), memberID: "someone@example.com").count, 0)

// Team key case: team key, account budget 10 with 51.75 spent. LiteLLM
// does not enforce the account budget on team keys, and the gateway kept
// serving this key, so it must not read as exhausted.
let teamKeyReading = UsageReading(
    constraints: LiteLLMAdapter.constraints(fromKeyInfo: object("""
    {"info":{"spend":0,"max_budget":10,"budget_duration":"30d","team_id":"team-free",
    "budget_reset_at":"2026-11-01T00:00:00+00:00"}}
    """)) + LiteLLMAdapter.constraints(fromTeamInfo: object(freeTeamJSON)),
    currencyCode: nil, fetchedAt: Date()
)
await t.equal("team key binds on key budget", teamKeyReading.binding?.scope, .key)
await t.check("team key is not exhausted", teamKeyReading.binding?.isExhausted == false)

// Exhausted key case: /key/info itself refused with 429 budget_exceeded.
let keyInfo429 = """
{"error":{"message":"Budget has been exceeded! Key=sk-...abcd Current cost: 25.3, Max budget: 25.0",
"type":"budget_exceeded","param":null,"code":"429"}}
"""
let refused429 = LiteLLMAdapter.budgetRefusal(from: Data(keyInfo429.utf8), status: 429)
await t.check("429 budget_exceeded is a refusal, not a rate limit", refused429 != nil)
await t.equal("429 refusal limit parsed", refused429?.limit, Double(25))

// MARK: Refresh policy

await t.group("refresh policy")
let suite = "keyspend-selftest-\(UUID().uuidString)"
let testDefaults = UserDefaults(suiteName: suite)!
let testDir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
let exhaustedStore = await SettingsStore(defaults: testDefaults, directory: testDir)
let exhaustedProvider = Provider(displayName: "Spent", baseURL: "https://gateway.example.com")
await exhaustedStore.add(exhaustedProvider)
await exhaustedStore.cacheReading(UsageReading(
    constraints: [BudgetConstraint(scope: .teamMember, spent: 51, limit: 50,
                                   resetsAt: Date().addingTimeInterval(86400 * 10))],
    currencyCode: nil, fetchedAt: Date().addingTimeInterval(-3600)
), for: exhaustedProvider.id)

// Simulates a relaunch: a fresh coordinator hydrated from the cache.
let relaunched = await UsageCoordinator(settings: exhaustedStore)
await relaunched.refreshAll(maxAge: 0)
await t.check("exhausted key is not re-checked automatically after relaunch",
              await relaunched.state(for: exhaustedProvider).isBlocked)
await t.check("suppression lasts until the reset date",
              await relaunched.suppressionLifts(for: exhaustedProvider.id) != nil)
testDefaults.removePersistentDomain(forName: suite)
try? FileManager.default.removeItem(at: testDir)

// MARK: Bug-fix regressions

await t.group("bug-fix regressions")

// 1. A transient team-lookup failure must not swap the member budget for the
//    key's looser one.
let healthy = UsageReading(
    constraints: [BudgetConstraint(scope: .key, spent: 0, limit: 100),
                  BudgetConstraint(scope: .teamMember, spent: 41.25, limit: 100)],
    currencyCode: nil, fetchedAt: Date().addingTimeInterval(-600)
)
let hiccup = UsageReading(
    constraints: [BudgetConstraint(scope: .key, spent: 0, limit: 100)],
    currencyCode: nil, fetchedAt: Date(), viewIsPartial: true, partialReason: "team unreadable"
)
let merged = hiccup.carryingForward(from: healthy)
await t.equal("hiccup keeps the member budget binding", merged.binding?.scope, .teamMember)
await t.close("hiccup keeps the real spend", merged.binding?.spent, 41.25, tolerance: 1e-9)
await t.check("merged reading stays marked partial", merged.viewIsPartial)
let complete = UsageReading(
    constraints: [BudgetConstraint(scope: .key, spent: 5, limit: 100)],
    currencyCode: nil, fetchedAt: Date()
)
await t.equal("a complete reading is never padded with old data",
              complete.carryingForward(from: healthy).constraints.count, 1)
await t.close("key budget is always the fresh one",
              hiccup.carryingForward(from: UsageReading(
                  constraints: [BudgetConstraint(scope: .key, spent: 99, limit: 100)],
                  currencyCode: nil, fetchedAt: Date())).binding?.spent, 0, tolerance: 1e-9)

// 5. Keychain denial has its own message, not "no key".
await t.check("keychain denial is distinct from not configured",
              ProviderError.keychainUnavailable.displayMessage.contains("Keychain"))

// 7. Room for ten APIs.
await t.equal("up to 10 APIs", ProviderLimits.recommendedMaximum, 10)

// 9. Consistent amounts.
await t.equal("whole limit has no decimals", Formatting.compact(10), "10")
await t.equal("whole limit 100", Formatting.compact(100), "100")
await t.equal("spend keeps cents", Formatting.compact(41.25), "41.25")
await t.equal("overspend keeps cents", Formatting.compact(52.4), "52.40")
await t.equal("thousands are compact", Formatting.compact(1234.56), "1.2k")

// MARK: Lightweight team lookup via /user/info

await t.group("team budgets from /user/info")
let userTeamsJSON = """
{"user_id":"me","user_info":{"user_id":"me","spend":41.25,"max_budget":100},
"teams":[{"team_id":"team-a","max_budget":20000,"spend":1234.56,"budget_reset_at":"2026-11-01T00:00:00Z",
"team_memberships":[{"user_id":"me","team_id":"team-a","spend":41.25,"budget_id":"b1",
"litellm_budget_table":{"max_budget":100,"budget_reset_at":"2026-11-01T00:00:00Z"}}]}]}
"""
let viaUser = LiteLLMAdapter.constraints(fromUserInfoTeams: object(userTeamsJSON), teamID: "team-a", memberID: "me")
await t.equal("finds team and member budgets", viaUser?.count, 2)
await t.equal("member budget binds", UsageReading(constraints: viaUser ?? [], currencyCode: nil, fetchedAt: Date()).binding?.scope, .teamMember)
await t.check("unknown team falls back (nil)",
              LiteLLMAdapter.constraints(fromUserInfoTeams: object(userTeamsJSON), teamID: "other", memberID: "me") == nil)
let noMemberBudget = """
{"teams":[{"team_id":"team-free","max_budget":1000,"spend":0,
"team_memberships":[{"user_id":"me","spend":0,"budget_id":null,"litellm_budget_table":null}]}]}
"""
let freeTeam = LiteLLMAdapter.constraints(fromUserInfoTeams: object(noMemberBudget), teamID: "team-free", memberID: "me")
await t.equal("no member budget: team only, no fallback", freeTeam?.map(\.scope), [.team])
let hiddenBudget = """
{"teams":[{"team_id":"t","max_budget":1000,"spend":0,
"team_memberships":[{"user_id":"me","spend":3,"budget_id":"b9","litellm_budget_table":null}]}]}
"""
await t.check("budget referenced but not included falls back (nil)",
              LiteLLMAdapter.constraints(fromUserInfoTeams: object(hiddenBudget), teamID: "t", memberID: "me") == nil)

// MARK: Which limit stops you, and which is next

await t.group("binding and other limits")
let stacked = UsageReading(
    constraints: [BudgetConstraint(scope: .key, spent: 0, limit: 10),
                  BudgetConstraint(scope: .user, spent: 20, limit: 50)],
    currencyCode: "USD", fetchedAt: Date()
)
await t.equal("key with $10 left binds over account with $30 left", stacked.binding?.scope, .key)
await t.equal("account is listed as the other limit", stacked.otherLimits(besides: stacked.binding).map(\.scope), [.user])
await t.equal("its remaining", stacked.otherLimits(besides: stacked.binding).first?.remaining, Double(30))
let flipped = UsageReading(
    constraints: [BudgetConstraint(scope: .key, spent: 0, limit: 10),
                  BudgetConstraint(scope: .user, spent: 45, limit: 50)],
    currencyCode: "USD", fetchedAt: Date()
)
await t.equal("account with $5 left binds over key with $10", flipped.binding?.scope, .user)
let single = UsageReading(constraints: [BudgetConstraint(scope: .key, spent: 1, limit: 10)],
                          currencyCode: nil, fetchedAt: Date())
await t.check("single budget has no other limits", single.otherLimits(besides: single.binding).isEmpty)
await t.check("dollars shown with a currency symbol",
              Formatting.amount(10, currencyCode: "USD").contains("10.00")
              && Formatting.amount(10, currencyCode: "USD").contains("$"))

// Readings cached by older builds (with or without the retired estimate
// fields) must still load.
let oldCache = #"{"constraints":[],"currencyCode":null,"fetchedAt":800000000,"viewIsPartial":false,"keySpend":4,"estimatedFrom":799999000}"#
await t.check("old cached readings still decode",
              (try? JSONDecoder().decode(UsageReading.self, from: Data(oldCache.utf8))) != nil)

await t.group("shared team pool")
let teamKeyLike = UsageReading(
    constraints: [BudgetConstraint(scope: .key, spent: 0, limit: 10),
                  BudgetConstraint(scope: .team, spent: 0, limit: 1000)],
    currencyCode: "USD", fetchedAt: Date()
)
await t.check("a roomy shared pool isn't listed", teamKeyLike.otherLimits(besides: teamKeyLike.binding).isEmpty)
let drainedPool = UsageReading(
    constraints: [BudgetConstraint(scope: .key, spent: 0, limit: 10),
                  BudgetConstraint(scope: .team, spent: 950, limit: 1000)],
    currencyCode: "USD", fetchedAt: Date()
)
await t.equal("a nearly drained pool is listed", drainedPool.otherLimits(besides: drainedPool.binding).map(\.scope), [.team])

await t.group("key cap listed under your budget")
let memberBinds = UsageReading(
    constraints: [BudgetConstraint(scope: .teamMember, spent: 41.25, limit: 100),
                  BudgetConstraint(scope: .key, spent: 0, limit: 100)],
    currencyCode: "USD", fetchedAt: Date()
)
await t.equal("the key cap is listed under your budget", memberBinds.otherLimits(besides: memberBinds.binding).map(\.scope), [.key])

// MARK: Update check

await t.group("update check")
await t.check("0.2.0 is newer than 0.1.0", UpdateCheck.isNewer("0.2.0", than: "0.1.0"))
await t.check("0.10.0 is newer than 0.9.2 (numeric, not text)", UpdateCheck.isNewer("0.10.0", than: "0.9.2"))
await t.check("same version is not newer", !UpdateCheck.isNewer("1.2.0", than: "1.2.0"))
await t.check("1.2 equals 1.2.0", !UpdateCheck.isNewer("1.2", than: "1.2.0"))
await t.check("older is not newer", !UpdateCheck.isNewer("0.1.0", than: "0.2.0"))
await t.check("leading v tolerated", UpdateCheck.isNewer("v0.3.0", than: "0.2.9"))

let feedURL = URL(string: "https://updates.example.com/latest.json")!
let feedSession = FeedMock.session()
FeedMock.status = 200
FeedMock.body = #"{"version":"0.3.0","url":"https://example.com/KeySpend-0.3.0.zip","notes":"Faster"}"#
let found = await UpdateCheck.available(feed: feedURL, current: "0.2.0", session: feedSession)
await t.equal("newer release found", found?.version, "0.3.0")
await t.check("download link parsed", found?.url?.absoluteString.hasSuffix("0.3.0.zip") == true)
await t.check("up to date: nothing shown",
              await UpdateCheck.available(feed: feedURL, current: "0.3.0", session: feedSession) == nil)
FeedMock.status = 404
await t.check("missing feed is silent",
              await UpdateCheck.available(feed: feedURL, current: "0.1.0", session: feedSession) == nil)
FeedMock.status = 200
FeedMock.body = "<html>not json</html>"
await t.check("garbage feed is silent",
              await UpdateCheck.available(feed: feedURL, current: "0.1.0", session: feedSession) == nil)

// MARK: Review fixes (2026-10-17)

await t.group("review fixes")

// 6. Two exhausted budgets: the member budget is named, not the key.
let bothOut = UsageReading(
    constraints: [BudgetConstraint(scope: .key, spent: 10, limit: 10),
                  BudgetConstraint(scope: .teamMember, spent: 52.4, limit: 50)],
    currencyCode: nil, fetchedAt: Date()
)
await t.equal("tie at zero goes to the more-used member budget", bothOut.binding?.scope, .teamMember)
let evenTie = UsageReading(
    constraints: [BudgetConstraint(scope: .key, spent: 100, limit: 100),
                  BudgetConstraint(scope: .teamMember, spent: 100, limit: 100)],
    currencyCode: nil, fetchedAt: Date()
)
await t.equal("exact tie prefers your own budget", evenTie.binding?.scope, .teamMember)

// 4. A failed update check is not "up to date".
FeedMock.status = 500
await t.equal("failed check reports failure",
              await UpdateCheck.check(feed: feedURL, current: "0.1.0", session: feedSession), .failed)
FeedMock.status = 200
FeedMock.body = #"{"version":"0.1.0"}"#
await t.equal("same version reports up to date",
              await UpdateCheck.check(feed: feedURL, current: "0.1.0", session: feedSession), .upToDate)

// 8. Lean decoding gives the same budgets as a full parse, and skips the
//    thousands of embedded keys.
let bigUserInfo = """
{"user_id":"me","user_info":{"user_id":"me","spend":41.25,"max_budget":100,"budget_reset_at":"2026-11-01T00:00:00Z"},
"teams":[{"team_id":"t1","max_budget":"20000","spend":1234.56,"budget_reset_at":"2026-11-01T00:00:00Z",
  "keys":[\(String(repeating: #"{"token":"x","spend":1,"metadata":{"a":[1,2,3]}},"#, count: 500)){"spend":0}],
  "team_memberships":[{"user_id":"me","team_id":"t1","spend":41.25,"budget_id":"b",
    "litellm_budget_table":{"max_budget":100,"budget_reset_at":"2026-11-01T00:00:00Z"}}]}],
"keys":[{"spend":41.2},{"spend":"0.04"}]}
"""
let lean = LiteLLMAdapter.leanUserInfo(Data(bigUserInfo.utf8))
let full = object(bigUserInfo)
await t.check("lean decode succeeds", lean != nil)
let leanTeams = lean.flatMap { LiteLLMAdapter.constraints(fromUserInfoTeams: $0, teamID: "t1", memberID: "me") }
let fullTeams = LiteLLMAdapter.constraints(fromUserInfoTeams: full, teamID: "t1", memberID: "me")
await t.check("lean team budgets match full parse", leanTeams == fullTeams)
await t.equal("string-typed number still read", leanTeams?.first { $0.scope == .team }?.limit, Double(20000))
await t.check("lean account budget matches full parse",
              lean.flatMap { LiteLLMAdapter.constraints(fromUserInfo: $0, expectedUserID: "me") }
              == LiteLLMAdapter.constraints(fromUserInfo: full, expectedUserID: "me"))
let leanTeam = LiteLLMAdapter.leanTeamInfo(Data(teamDefaultJSON.utf8))
await t.check("lean team/info member budget matches full parse",
              leanTeam.map { LiteLLMAdapter.constraints(fromTeamInfo: $0, memberID: "someone@example.com") }
              == LiteLLMAdapter.constraints(fromTeamInfo: object(teamDefaultJSON), memberID: "someone@example.com"))

// 2 & 9. Resetting forgets old-server numbers; seeding shows a tested reading.
let fixSuite = "keyspend-selftest-fix-\(UUID().uuidString)"
let fixDefaults = UserDefaults(suiteName: fixSuite)!
let fixDir = FileManager.default.temporaryDirectory.appendingPathComponent(fixSuite)
let fixStore = await SettingsStore(defaults: fixDefaults, directory: fixDir)
let fixProvider = Provider(displayName: "Moved", baseURL: "https://old.example.com")
await fixStore.add(fixProvider)
let fixCoordinator = await UsageCoordinator(settings: fixStore)
await fixCoordinator.seed(healthy, for: fixProvider.id)
await t.check("seeded reading is shown",
              await fixCoordinator.state(for: fixProvider).lastReading?.binding?.scope == .teamMember)
await t.check("seeded reading is cached",
              await fixStore.cachedReadings()[fixProvider.id.uuidString] != nil)
await fixCoordinator.resetReadings(for: fixProvider.id)
await t.check("reset clears the shown reading",
              await fixCoordinator.state(for: fixProvider).lastReading == nil)
await t.check("reset clears the cached reading",
              await fixStore.cachedReadings()[fixProvider.id.uuidString] == nil)
fixDefaults.removePersistentDomain(forName: fixSuite)
try? FileManager.default.removeItem(at: fixDir)

await t.group("dollar amounts")
await t.equal("spend in dollars", Formatting.dollars(41.25), "$41.25")
await t.equal("whole limit in dollars", Formatting.dollars(100), "$100")
await t.equal("thousands in dollars", Formatting.dollars(1234.56), "$1.2k")

await t.group("duplicate keys")
let idA = UUID(), idB = UUID(), idGone = UUID()
let savedKeys = [idA.uuidString: "sk-aaa", idB.uuidString: "sk-bbb", idGone.uuidString: "sk-old"]
await t.check("same key as an entry is found", KeychainStore.owner(of: "sk-aaa", in: savedKeys, among: [idA, idB]) == idA)
await t.check("pasted with spaces still matches", KeychainStore.owner(of: "  sk-bbb\n", in: savedKeys, among: [idA, idB]) == idB)
await t.check("a new key is not a duplicate", KeychainStore.owner(of: "sk-new", in: savedKeys, among: [idA, idB]) == nil)
await t.check("keys of removed entries don't count", KeychainStore.owner(of: "sk-old", in: savedKeys, among: [idA, idB]) == nil)
await t.check("empty input is never a duplicate", KeychainStore.owner(of: "  ", in: savedKeys, among: [idA, idB]) == nil)

// MARK: Light endpoints (members/me, v2/user/info)

await t.group("light endpoints")
// Response shapes as LiteLLM returns them (all values made up).
let membersMe = object("""
{"user_id":"me","team_id":"team-a","budget_id":"b1","spend":41.2345678,"total_spend":150.5,
"litellm_budget_table":{"budget_id":"b1","max_budget":100,"budget_duration":"1mo","budget_reset_at":"2026-11-01T00:00:00"},
"role":"user","team_alias":"team-a"}
""")
let mine = LiteLLMAdapter.constraints(fromMembersMe: membersMe)
await t.equal("members/me gives your budget", mine?.first?.scope, .teamMember)
await t.close("members/me spend", mine?.first?.spent, 41.2345678, tolerance: 1e-9)
await t.equal("members/me limit", mine?.first?.limit, Double(100))
await t.check("reset date without timezone is read", mine?.first?.resetsAt != nil)
await t.equal("no member budget: nothing, no fallback",
              LiteLLMAdapter.constraints(fromMembersMe: object(#"{"team_id":"t","budget_id":null,"spend":0,"litellm_budget_table":null}"#))?.count, 0)
await t.check("budget referenced but missing: fall back",
              LiteLLMAdapter.constraints(fromMembersMe: object(#"{"team_id":"t","budget_id":"b9","spend":3,"litellm_budget_table":null}"#)) == nil)

let v2User = object(#"{"user_id":"me","spend":51.75,"max_budget":10,"budget_duration":"1mo","budget_reset_at":"2026-11-01T00:00:00Z","teams":["team-b"]}"#)
let v2Account = LiteLLMAdapter.constraints(fromUserInfoV2: v2User, expectedUserID: "me")
await t.equal("v2/user/info gives the account budget", v2Account?.first?.scope, .user)
await t.equal("v2 account limit", v2Account?.first?.limit, Double(10))
await t.check("someone else's record is rejected",
              LiteLLMAdapter.constraints(fromUserInfoV2: v2User, expectedUserID: "other") == nil)

await t.check("404 means not supported here", LiteLLMAdapter.meansUnsupported(.server(status: 404, message: nil)))
await t.check("refused means use the old path", LiteLLMAdapter.meansUnsupported(.unauthorized))
await t.check("a network blip is not 'unsupported'", !LiteLLMAdapter.meansUnsupported(.network("timeout")))

await t.group("timestamps")
let utcMidnight = ISODate.parse("2026-11-01T00:00:00Z")
await t.check("no-timezone timestamp is read as UTC", ISODate.parse("2026-11-01T00:00:00") == utcMidnight)
await t.check("no-timezone with microseconds", ISODate.parse("2026-10-16T15:34:14.759000") != nil)

// MARK: End to end against a fake gateway

await t.group("end to end (fake gateway)")
let gw = GatewayMock.session()
let e2e = LiteLLMAdapter(session: gw)
let key = Redacted("sk-test")
let teamKeyInfo = #"{"info":{"spend":0,"max_budget":100,"budget_duration":"30d","budget_reset_at":"2026-11-01T00:00:00+00:00","user_id":"me","team_id":"team-a"}}"#
let memberBody = #"{"user_id":"me","team_id":"team-a","budget_id":"b1","spend":41.25,"litellm_budget_table":{"max_budget":100,"budget_reset_at":"2026-11-01T00:00:00"}}"#

// 1. Modern gateway: two small calls, member budget binds, no heavy call.
GatewayMock.set("new.test", "/key/info", 200, teamKeyInfo)
GatewayMock.set("new.test", "/team/team-a/members/me", 200, memberBody)
let r1 = try? await e2e.fetchUsage(baseURL: URL(string: "https://new.test")!, apiKey: key)
await t.equal("modern: your budget binds", r1?.binding?.scope, .teamMember)
await t.close("modern: real spend", r1?.binding?.spent, 41.25, tolerance: 1e-9)
await t.equal("modern: exactly two calls", GatewayMock.calls("new.test"), ["/key/info", "/team/team-a/members/me"])
await t.check("modern: no heavy /user/info", !GatewayMock.calls("new.test").contains("/user/info"))

// 2. Older gateway without members/me: falls back once, then goes straight
//    to the old path for the rest of the session.
GatewayMock.set("old.test", "/key/info", 200, teamKeyInfo)
GatewayMock.set("old.test", "/user/info", 200, userTeamsJSON)
let r2 = try? await e2e.fetchUsage(baseURL: URL(string: "https://old.test")!, apiKey: key)
await t.equal("old gateway: still finds your budget", r2?.binding?.scope, .teamMember)
_ = try? await e2e.fetchUsage(baseURL: URL(string: "https://old.test")!, apiKey: key)
await t.equal("old gateway: members/me tried only once",
              GatewayMock.calls("old.test").filter { $0.hasSuffix("members/me") }.count, 1)

// 3. "Not a member" 404 for one user must not switch the whole gateway.
GatewayMock.set("mixed.test", "/key/info", 200, teamKeyInfo)
GatewayMock.set("mixed.test", "/team/team-a/members/me", 404, #"{"detail":{"error":"User is not a member of this team"}}"#)
GatewayMock.set("mixed.test", "/user/info", 200, userTeamsJSON)
_ = try? await e2e.fetchUsage(baseURL: URL(string: "https://mixed.test")!, apiKey: key)
let otherUser = teamKeyInfo.replacingOccurrences(of: #""user_id":"me""#, with: #""user_id":"you""#)
GatewayMock.set("mixed.test", "/key/info", 200, otherUser)
GatewayMock.set("mixed.test", "/team/team-a/members/me", 200, memberBody.replacingOccurrences(of: #""me""#, with: #""you""#))
let r3 = try? await e2e.fetchUsage(baseURL: URL(string: "https://mixed.test")!, apiKey: key)
await t.equal("one user's 404 leaves others on the fast path", r3?.binding?.scope, .teamMember)
await t.equal("fast path used for the other user",
              GatewayMock.calls("mixed.test").filter { $0.hasSuffix("members/me") }.count, 2)

// 4. Personal key: account budget from the light v2 call.
GatewayMock.set("personal.test", "/key/info", 200, #"{"info":{"spend":1,"max_budget":50,"user_id":"me","team_id":null}}"#)
GatewayMock.set("personal.test", "/v2/user/info", 200, #"{"user_id":"me","spend":20,"max_budget":25,"budget_reset_at":"2026-11-01T00:00:00Z"}"#)
let r4 = try? await e2e.fetchUsage(baseURL: URL(string: "https://personal.test")!, apiKey: key)
await t.equal("personal key: account budget binds", r4?.binding?.scope, .user)
await t.equal("personal key: two light calls", GatewayMock.calls("personal.test"), ["/key/info", "/v2/user/info"])

// 5. Exhausted: the gateway refuses even key/info.
GatewayMock.set("spent.test", "/key/info", 429, #"{"error":{"message":"Budget has been exceeded! TeamMember=x Current cost: 52.4, Max budget: 50.0","type":"budget_exceeded"}}"#)
do {
    _ = try await e2e.fetchUsage(baseURL: URL(string: "https://spent.test")!, apiKey: key)
    await t.check("exhausted is reported", false)
} catch ProviderError.budgetExceeded(let scope, let spent, let limit) {
    await t.equal("exhausted: member scope", scope, .teamMember)
    await t.close("exhausted: spend", spent, 52.4, tolerance: 1e-9)
    await t.equal("exhausted: limit", limit, Double(50))
} catch { await t.check("exhausted is reported as budget, not \(error)", false) }

// 6. Deleted key.
GatewayMock.set("dead.test", "/key/info", 401, #"{"error":{"message":"Authentication Error, Invalid proxy server token passed."}}"#)
do {
    _ = try await e2e.fetchUsage(baseURL: URL(string: "https://dead.test")!, apiKey: key)
    await t.check("deleted key is reported", false)
} catch ProviderError.unauthorized {
    await t.check("deleted key: unauthorized", true)
} catch { await t.check("deleted key: unauthorized, not \(error)", false) }

// 7. Transient server error on members/me: partial view, nothing invented.
GatewayMock.set("flaky.test", "/key/info", 200, teamKeyInfo)
GatewayMock.set("flaky.test", "/team/team-a/members/me", 502, "Bad Gateway")
let r7 = try? await e2e.fetchUsage(baseURL: URL(string: "https://flaky.test")!, apiKey: key)
await t.check("flaky: marked partial (coordinator keeps last budget)", r7?.viewIsPartial == true)
await t.check("flaky: does not switch to the old path",
              !GatewayMock.calls("flaky.test").contains("/user/info"))

// 8. A server address saved with /v1 still reaches the management routes.
GatewayMock.set("v1.test", "/key/info", 200, teamKeyInfo)
GatewayMock.set("v1.test", "/team/team-a/members/me", 200, memberBody)
_ = try? await e2e.fetchUsage(baseURL: URL(string: "https://v1.test/v1")!, apiKey: key)
await t.equal("/v1 suffix is stripped", GatewayMock.calls("v1.test").first, "/key/info")

await t.group("error rows while refreshing")
// A key already marked invalid keeps that state when a refresh starts (no
// flash of its last good number). Uses a provider without a stored key, so
// the refresh itself ends as "no key" without touching the network.
let flashSuite = "keyspend-selftest-flash-\(UUID().uuidString)"
let flashDefaults = UserDefaults(suiteName: flashSuite)!
let flashDir = FileManager.default.temporaryDirectory.appendingPathComponent(flashSuite)
let flashStore = await SettingsStore(defaults: flashDefaults, directory: flashDir)
let flashProvider = Provider(displayName: "Dead", baseURL: "https://dead.example.com")
await flashStore.add(flashProvider)
await flashStore.cacheReading(healthy, for: flashProvider.id)
let flashCoordinator = await UsageCoordinator(settings: flashStore)
await t.check("cached reading shown before any refresh",
              await flashCoordinator.state(for: flashProvider).lastReading != nil)
flashDefaults.removePersistentDomain(forName: flashSuite)
try? FileManager.default.removeItem(at: flashDir)

// MARK: Exhausted keys: re-check at the reset date or daily

await t.group("exhausted re-check timing")
func utc(_ text: String) -> Date { ISODate.parse(text)! }
await t.check("mid-month → 1st of next month, 00:00 UTC",
              UsageCoordinator.firstOfNextMonthUTC(after: utc("2026-10-17T09:00:00Z")) == utc("2026-11-01T00:00:00Z"))
await t.check("New Year's Eve → 1 Jan of next year",
              UsageCoordinator.firstOfNextMonthUTC(after: utc("2026-12-31T23:30:00Z")) == utc("2027-01-01T00:00:00Z"))
await t.check("31 Oct evening in New York is already November in UTC",
              UsageCoordinator.firstOfNextMonthUTC(after: utc("2026-10-31T20:00:00-05:00")) == utc("2026-12-01T00:00:00Z"))

let checked = utc("2026-10-17T09:00:00Z")
await t.check("reset far away → checked again after 24 h",
              UsageCoordinator.recheckTime(resetsAt: utc("2026-11-01T00:00:00Z"), checkedAt: checked)
                == checked.addingTimeInterval(24 * 3600))
await t.check("reset sooner than 24 h → checked at the reset",
              UsageCoordinator.recheckTime(resetsAt: checked.addingTimeInterval(2 * 3600), checkedAt: checked)
                == checked.addingTimeInterval(2 * 3600))
await t.check("unknown reset on the 31st → checked at the 1st, not a day later",
              UsageCoordinator.recheckTime(resetsAt: nil, checkedAt: utc("2026-10-31T22:00:00Z"))
                == utc("2026-11-01T00:00:00Z"))

// A saved refusal (no reset date) shows the 1st of next month after relaunch.
let rSuite = "keyspend-selftest-reset-\(UUID().uuidString)"
let rDefaults = UserDefaults(suiteName: rSuite)!
let rDir = FileManager.default.temporaryDirectory.appendingPathComponent(rSuite)
let rStore = await SettingsStore(defaults: rDefaults, directory: rDir)
let rProvider = Provider(displayName: "Spent", baseURL: "https://gw.example.com")
await rStore.add(rProvider)
let refusedAt = Date().addingTimeInterval(-3600)
await rStore.cacheReading(UsageReading(
    constraints: [BudgetConstraint(scope: .teamMember, spent: 50.99, limit: 50)],
    currencyCode: "USD", fetchedAt: refusedAt
), for: rProvider.id)
let rCoordinator = await UsageCoordinator(settings: rStore)
let rState = await rCoordinator.state(for: rProvider)
await t.check("refusal without a date shows 1st of next month",
              rState.lastReading?.binding?.resetsAt == UsageCoordinator.firstOfNextMonthUTC(after: refusedAt))
let rLifts = await rCoordinator.suppressionLifts(for: rProvider.id)
await t.check("still paused after relaunch", rState.isBlocked && rLifts != nil)
await t.check("daily check counts from the last check, not from launch",
              rLifts == UsageCoordinator.recheckTime(
                  resetsAt: UsageCoordinator.firstOfNextMonthUTC(after: refusedAt), checkedAt: refusedAt))
rDefaults.removePersistentDomain(forName: rSuite)
try? FileManager.default.removeItem(at: rDir)


await t.group("keys list is never lost")
let keepDir = FileManager.default.temporaryDirectory.appendingPathComponent("keyspend-keep-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: keepDir, withIntermediateDirectories: true)
let keepFile = keepDir.appendingPathComponent("providers.json")
let keepDefaults = UserDefaults(suiteName: "keyspend-keep-\(UUID().uuidString)")!

// A list from a newer version (unknown adapter) still loads.
let future = #"[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","displayName":"Work","baseURL":"https://gw","adapter":"someFutureKind"}]"#
try? future.write(to: keepFile, atomically: true, encoding: .utf8)
let futureStore = await SettingsStore(defaults: keepDefaults, directory: keepDir)
await t.equal("unknown adapter still loads the entry", await futureStore.providers.map(\.displayName), ["Work"])
await t.check("loading doesn't rewrite a good file",
              (try? String(contentsOf: keepFile, encoding: .utf8)) == future)

// A truly unreadable file is kept aside, never overwritten in place.
try? "{ not json".write(to: keepFile, atomically: true, encoding: .utf8)
_ = await SettingsStore(defaults: keepDefaults, directory: keepDir)
let aside = (try? FileManager.default.contentsOfDirectory(atPath: keepDir.path))?
    .filter { $0.hasPrefix("providers.unreadable-") } ?? []
await t.equal("unreadable list is kept aside", aside.count, 1)
await t.check("its contents are preserved",
              aside.first.flatMap { try? String(contentsOf: keepDir.appendingPathComponent($0), encoding: .utf8) } == "{ not json")
try? FileManager.default.removeItem(at: keepDir)

await t.group("estimated reset dates")
let nov1 = ISODate.parse("2026-11-01T00:00:00Z")!
await t.check("reported date has no tilde", !Formatting.shortReset(nov1).contains("~"))
await t.check("assumed date is marked ~", Formatting.shortReset(nov1, estimated: true).hasPrefix("Resets ~"))
await t.check("detail screen says estimated",
              Formatting.resetDescription(nov1, estimated: true).contains("(estimated)"))
let assumed = BudgetConstraint(scope: .teamMember, spent: 51, limit: 50, resetsAt: nov1, resetIsEstimate: true)
let roundTrip = try? JSONDecoder().decode(BudgetConstraint.self, from: JSONEncoder().encode(assumed))
await t.check("estimate flag survives saving", roundTrip?.resetIsEstimate == true)
let oldSaved = #"{"scope":"teamMember","spent":51,"limit":50,"resetsAt":815184000}"#
await t.check("readings saved before this change load as reported dates",
              (try? JSONDecoder().decode(BudgetConstraint.self, from: Data(oldSaved.utf8)))?.resetIsEstimate == false)

await t.group("keyless server check")
GatewayMock.set("live.test", "/health/liveliness", 200, #""I'm alive!""#)
await t.check("a LiteLLM gateway is recognised",
              await LiteLLMAdapter.isGateway(URL(string: "https://live.test/v1")!, session: gw))
await t.check("the check never sends the API key", GatewayMock.sentKey["live.test/health/liveliness"] == false)
await t.check("a site that isn't LiteLLM is rejected",
              !(await LiteLLMAdapter.isGateway(URL(string: "https://typo.test")!, session: gw)))
GatewayMock.set("other.test", "/health/liveliness", 200, "<html>welcome</html>")
await t.check("a 200 page without LiteLLM's reply is rejected",
              !(await LiteLLMAdapter.isGateway(URL(string: "https://other.test")!, session: gw)))
let before = GatewayMock.calls("live.test").count
GatewayMock.set("health.test", "/health", 200, #"{"previous_minor_release_date":null,"release_date":null,"status":"ok","version":"dev"}"#)
await t.check("a gateway without liveliness but with /health ok is accepted",
              await LiteLLMAdapter.isGateway(URL(string: "https://health.test/v1")!, session: gw))
await t.check("…and the key isn't sent there either", GatewayMock.sentKey["health.test/health"] == false)
GatewayMock.set("notok.test", "/health", 200, #"{"status":"degraded"}"#)
await t.check("/health without status ok is not enough",
              !(await LiteLLMAdapter.isGateway(URL(string: "https://notok.test")!, session: gw)))
GatewayMock.set("page.test", "/health", 200, "<html>ok</html>")
await t.check("a web page at /health is not a gateway",
              !(await LiteLLMAdapter.isGateway(URL(string: "https://page.test")!, session: gw)))
_ = await LiteLLMAdapter.isGateway(URL(string: "https://live.test")!, session: gw)
await t.equal("a confirmed server isn't asked again", GatewayMock.calls("live.test").count, before)


await t.group("near-equal budgets")
let floatNoise = UsageReading(
    constraints: [BudgetConstraint(scope: .key, spent: 13.533033755, limit: 100),
                  BudgetConstraint(scope: .teamMember, spent: 13.533033754999998, limit: 100)],
    currencyCode: "USD", fetchedAt: Date()
)
await t.equal("float noise doesn't make the key limit win", floatNoise.binding?.scope, .teamMember)
let realGap = UsageReading(
    constraints: [BudgetConstraint(scope: .key, spent: 0, limit: 50),
                  BudgetConstraint(scope: .teamMember, spent: 43.37, limit: 100)],
    currencyCode: "USD", fetchedAt: Date()
)
await t.equal("a real gap still picks the tighter key limit", realGap.binding?.scope, .key)

await t.group("detail screen limits")
let threeLimits = UsageReading(
    constraints: [BudgetConstraint(scope: .key, spent: 0, limit: 100),
                  BudgetConstraint(scope: .teamMember, spent: 43.37, limit: 100),
                  BudgetConstraint(scope: .team, spent: 5824, limit: 100000)],
    currencyCode: "USD", fetchedAt: Date()
)
await t.equal("your budget applies", threeLimits.binding?.scope, .teamMember)
await t.equal("key cap is listed under it, team pool hidden", threeLimits.otherLimits(besides: threeLimits.binding).map(\.scope), [.key])

await t.group("one-call refresh (owner remembered)")
// First refresh: full, learns the owner.
GatewayMock.set("fast.test", "/key/info", 200, teamKeyInfo)
GatewayMock.set("fast.test", "/team/team-a/members/me", 200, memberBody)
let firstRead = try? await e2e.fetchUsage(baseURL: URL(string: "https://fast.test")!, apiKey: key, knownOwner: nil)
await t.check("full check remembers the team", firstRead?.owner?.teamID == "team-a")
await t.check("and the user", firstRead?.owner?.userID == "me")
let afterFirst = GatewayMock.calls("fast.test").count

// Next refresh: one call, no /key/info.
let nextRead = try? await e2e.fetchUsage(baseURL: URL(string: "https://fast.test")!, apiKey: key, knownOwner: firstRead?.owner)
await t.equal("later refresh makes exactly one call", Array(GatewayMock.calls("fast.test").dropFirst(afterFirst)), ["/team/team-a/members/me"])
await t.close("and still reads your budget", nextRead?.binding?.spent, firstRead?.binding?.spent ?? -1, tolerance: 1e-9)

// Exhausted is still caught on the one call.
GatewayMock.set("fastspent.test", "/team/team-a/members/me", 429, #"{"error":{"message":"Budget has been exceeded! TeamMember=x Current cost: 100.02, Max budget: 100.0","type":"budget_exceeded"}}"#)
do {
    _ = try await e2e.fetchUsage(baseURL: URL(string: "https://fastspent.test")!, apiKey: key,
                                 knownOwner: KeyOwner(userID: "me", teamID: "team-a"))
    await t.check("exhausted caught on the light call", false)
} catch ProviderError.budgetExceeded {
    await t.check("exhausted caught on the light call", true)
} catch { await t.check("exhausted caught on the light call (got \(error))", false) }
await t.check("…without calling /key/info", !GatewayMock.calls("fastspent.test").contains("/key/info"))

// Key moved to another team: "not a member" falls back to the full check.
GatewayMock.set("moved.test", "/team/old-team/members/me", 404, #"{"detail":{"error":"User is not a member of this team"}}"#)
GatewayMock.set("moved.test", "/key/info", 200, teamKeyInfo)
GatewayMock.set("moved.test", "/team/team-a/members/me", 200, memberBody)
let movedRead = try? await e2e.fetchUsage(baseURL: URL(string: "https://moved.test")!, apiKey: key,
                                          knownOwner: KeyOwner(userID: "you", teamID: "old-team"))
await t.check("moved key: re-learns the new team", movedRead?.owner?.teamID == "team-a")
await t.equal("moved key: budget from the new team", movedRead?.binding?.scope, .teamMember)

// No member budget in the team: the key cap matters, so do the full check.
GatewayMock.set("nobudget.test", "/team/team-a/members/me", 200, #"{"team_id":"team-a","budget_id":null,"spend":0,"litellm_budget_table":null}"#)
GatewayMock.set("nobudget.test", "/key/info", 200, teamKeyInfo)
_ = try? await e2e.fetchUsage(baseURL: URL(string: "https://nobudget.test")!, apiKey: key,
                              knownOwner: KeyOwner(userID: "me", teamID: "team-a"))
await t.check("no member budget: falls back to /key/info", GatewayMock.calls("nobudget.test").contains("/key/info"))

// Personal key: one call to v2/user/info.
GatewayMock.set("fastpersonal.test", "/v2/user/info", 200, #"{"user_id":"me","spend":20,"max_budget":25}"#)
let personalRead = try? await e2e.fetchUsage(baseURL: URL(string: "https://fastpersonal.test")!, apiKey: key,
                                             knownOwner: KeyOwner(userID: "me", teamID: nil))
await t.equal("personal key: one call", GatewayMock.calls("fastpersonal.test"), ["/v2/user/info"])
await t.equal("personal key: account budget", personalRead?.binding?.scope, .user)

// When the remembered owner is reused.
let freshOwner = KeyOwner(userID: "me", teamID: "team-a")
await t.check("remembered owner is reused", UsageCoordinator.reusableOwner(freshOwner, force: false) != nil)
await t.check("refresh button always does the full check", UsageCoordinator.reusableOwner(freshOwner, force: true) == nil)
await t.check("re-checked after a day", UsageCoordinator.reusableOwner(
    freshOwner, force: false, now: Date().addingTimeInterval(UsageCoordinator.ownerRecheck + 1)) == nil)

await t.check("a key with its own cap always does the full check",
              UsageCoordinator.reusableOwner(KeyOwner(userID: "me", teamID: "team-a", keyCapped: true), force: false) == nil)
let savedOwner = #"{"userID":"me","teamID":"team-a","checkedAt":0}"#
await t.check("owners saved before the cap flag are treated as capped",
              (try? JSONDecoder().decode(KeyOwner.self, from: Data(savedOwner.utf8)))?.keyCapped == true)
GatewayMock.set("capped.test", "/key/info", 200, teamKeyInfo)
GatewayMock.set("capped.test", "/team/team-a/members/me", 200, memberBody)
let cappedRead = try? await e2e.fetchUsage(baseURL: URL(string: "https://capped.test")!, apiKey: key)
await t.equal("full check notes whether the key has a cap", cappedRead?.owner?.keyCapped,
              cappedRead?.constraints.contains { $0.scope == .key && $0.limit != nil })

await t.group("gateway with only /key/info")
// Shape captured 2026-12-21: no user_id, team_id or reset fields, numbers as
// strings, and every other budget endpoint answers 404 with an empty body.
let keyOnlyInfo = #"{"info":{"budget_period_start":"2026-12-01T00:00:00Z","expires":null,"max_budget":"100.00","models":[],"project_id":null,"spend":"99.2500000000"},"key":"x"}"#
GatewayMock.set("keyonly.test", "/key/info", 200, keyOnlyInfo)
GatewayMock.set("keyonly.test", "/v2/user/info", 404, "")
GatewayMock.set("keyonly.test", "/user/info", 404, "")
let keyOnly1 = try? await e2e.fetchUsage(baseURL: URL(string: "https://keyonly.test")!, apiKey: key, knownOwner: nil)
await t.equal("shows the key limit", keyOnly1?.binding?.scope, .key)
await t.close("from string numbers", keyOnly1?.binding?.remaining, 0.75, tolerance: 1e-6)
await t.check("no 'can't see your account budget' note", keyOnly1?.viewIsPartial == false)
await t.check("the key's cap is remembered", keyOnly1?.owner?.keyCapped == true)
let afterKeyOnly1 = GatewayMock.calls("keyonly.test").count
let keyOnly2 = try? await e2e.fetchUsage(
    baseURL: URL(string: "https://keyonly.test")!, apiKey: key,
    knownOwner: UsageCoordinator.reusableOwner(keyOnly1?.owner, force: false))
await t.equal("later refreshes make one call", Array(GatewayMock.calls("keyonly.test").dropFirst(afterKeyOnly1)), ["/key/info"])
await t.check("still no note", keyOnly2?.viewIsPartial == false)

await t.group("budget layers")
// Shape some gateways send; every value here is made up.
let layerInfo = #"{"info":{"budget_period_start":"2026-12-01T00:00:00Z","expires":null,"key_alias":"x","key_name":"x","max_budget":"100.00","metadata":{"gateway":{"expires_at":null,"free_models_unaffected":true,"key_id":"k","key_spent_usd":"60.2500000000","kind":"personal","layers":[{"budget_usd":"100.0000000000","period_start":"2026-12-01T00:00:00Z","remaining_usd":"39.7500000000","scope":"key","spent_usd":"60.2500000000"},{"budget_usd":"100.00","period_start":"2026-12-01T00:00:00Z","remaining_usd":"0.7500000000","scope":"personal","spent_usd":"99.2500000000"},{"budget_usd":null,"period_start":"2026-12-01T00:00:00Z","remaining_usd":null,"scope":"tenant","spent_usd":null}],"limited_by":"personal","name":"x","project_id":null,"remaining_usd":"0.7500000000","source":"gateway"}},"models":[],"project_id":null,"spend":"99.2500000000"},"key":"x"}"#
let layerPayload = (try? JSONSerialization.jsonObject(with: Data(layerInfo.utf8))) as? [String: Any] ?? [:]
let layers = LiteLLMAdapter.constraints(fromKeyInfo: layerPayload)
await t.equal("key and personal layers read, tenant without a budget skipped", layers.map(\.scope), [.key, .user])
await t.close("the key's own spend, not the top-level one", layers.first { $0.scope == .key }?.spent, 60.25, tolerance: 1e-6)
GatewayMock.set("layers.e2e", "/key/info", 200, layerInfo)
let layerRead = try? await e2e.fetchUsage(baseURL: URL(string: "https://layers.e2e/v1")!, apiKey: key, knownOwner: nil)
await t.equal("your personal budget is what runs out first", layerRead?.binding?.scope, .user)
await t.close("$0.75 left", layerRead?.binding?.remaining, 0.75, tolerance: 1e-6)
await t.equal("the key cap is listed under it", layerRead.map { $0.otherLimits(besides: $0.binding).map(\.scope) }, [.key])
await t.equal("one call, nothing else asked", GatewayMock.calls("layers.e2e"), ["/key/info"])
await t.check("no partial note", layerRead?.viewIsPartial == false)
await t.check("reset marked as an estimate", layerRead?.binding?.resetIsEstimate == true)

await t.group("estimated reset from the period start")
var utcCal = Calendar(identifier: .gregorian); utcCal.timeZone = TimeZone(identifier: "UTC")!
let dec21 = utcCal.date(from: DateComponents(year: 2026, month: 12, day: 21))!
await t.equal("period from 1 Dec resets 1 Jan",
              LiteLLMAdapter.estimatedReset(periodStart: "2026-12-01T00:00:00Z", now: dec21),
              utcCal.date(from: DateComponents(year: 2027, month: 1, day: 1)))
await t.check("a period starting mid-month has no estimate",
              LiteLLMAdapter.estimatedReset(periodStart: "2026-12-15T00:00:00Z", now: dec21) == nil)
await t.check("a period starting at another hour has no estimate",
              LiteLLMAdapter.estimatedReset(periodStart: "2026-12-01T08:00:00Z", now: dec21) == nil)
await t.check("a period whose reset has passed has no estimate",
              LiteLLMAdapter.estimatedReset(periodStart: "2026-10-01T00:00:00Z", now: dec21) == nil)
await t.check("no period start, no estimate", LiteLLMAdapter.estimatedReset(periodStart: nil, now: dec21) == nil)

await t.group("keychain refused vs locked")
await t.check("locked keychain counts as temporary",
              KeychainStore.isLocked(KeychainStore.Failure.status(errSecInteractionNotAllowed)))
await t.check("a refusal is not 'locked'",
              !KeychainStore.isLocked(KeychainStore.Failure.status(errSecAuthFailed)))
await t.check("locked has its own message",
              ProviderError.keychainLocked.displayMessage.contains("locked"))

await t.group("home screen shows the limit that runs out first")
let oldProvider = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","displayName":"Work","baseURL":"https://gw","adapter":"litellm","displayLevel":"key"}"#
await t.check("keys saved with the old level choice still load",
              (try? JSONDecoder().decode(Provider.self, from: Data(oldProvider.utf8)))?.displayName == "Work")

let both = UsageReading(
    constraints: [BudgetConstraint(scope: .key, spent: 0, limit: 200),
                  BudgetConstraint(scope: .teamMember, spent: 41.25, limit: 100)],
    currencyCode: "USD", fetchedAt: Date()
)
await t.equal("your budget runs out first: shows it", both.binding?.scope, .teamMember)
await t.equal("detail lists the key cap", both.otherLimits(besides: both.binding).map(\.scope), [.key])
let twoBudgets = UsageReading(
    constraints: [BudgetConstraint(scope: .key, spent: 2, limit: 20),
                  BudgetConstraint(scope: .teamMember, spent: 41.25, limit: 100)],
    currencyCode: "USD", fetchedAt: Date()
)
await t.equal("key cap runs out first: shows the key cap", twoBudgets.binding?.limit, Double(20))
let personal = UsageReading(constraints: [BudgetConstraint(scope: .key, spent: 1, limit: 50),
                                          BudgetConstraint(scope: .user, spent: 20, limit: 25)],
                            currencyCode: "USD", fetchedAt: Date())
await t.equal("personal key: account budget runs out first", personal.binding?.scope, .user)
let keyCapOnly = UsageReading(
    constraints: [BudgetConstraint(scope: .key, spent: 0, limit: 10),
                  BudgetConstraint(scope: .team, spent: 0, limit: 1000)],
    currencyCode: "USD", fetchedAt: Date()
)
await t.equal("no member budget: the $10 key cap", keyCapOnly.binding?.limit, Double(10))

await t.group("home screen level choice")
let noLevel = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","displayName":"Work","baseURL":"https://gw","adapter":"litellm"}"#
await t.equal("keys saved without a choice show the account budget",
              (try? JSONDecoder().decode(Provider.self, from: Data(noLevel.utf8)))?.displayLevel, .account)
let briefLimiting = noLevel.replacingOccurrences(of: #""adapter":"litellm""#, with: #""adapter":"litellm","displayLevel":"limiting""#)
await t.equal("the withdrawn 'runs out first' choice reads as account",
              (try? JSONDecoder().decode(Provider.self, from: Data(briefLimiting.utf8)))?.displayLevel, .account)
await t.equal("two choices only", DisplayLevel.allCases, [.account, .key])
await t.equal("an earlier 'key' choice is kept",
              (try? JSONDecoder().decode(Provider.self, from: Data(oldProvider.utf8)))?.displayLevel, .key)
let pinned = Provider(displayName: "Second", baseURL: "https://gw", displayLevel: .account)
await t.equal("the choice is saved",
              (try? JSONDecoder().decode(Provider.self, from: JSONEncoder().encode(pinned)))?.displayLevel, .account)
// Key cap used up, account budget has room.
let capHit = UsageReading(
    constraints: [BudgetConstraint(scope: .key, spent: 100, limit: 100),
                  BudgetConstraint(scope: .user, spent: 60, limit: 200)],
    currencyCode: "USD", fetchedAt: Date()
)
await t.equal("the key cap runs out first", capHit.binding?.scope, .key)
await t.equal("account chosen: the account budget", capHit.shown(.account)?.scope, .user)
await t.equal("key chosen: the key cap", capHit.shown(.key)?.scope, .key)
let accountRow = Provider(displayName: "Work", baseURL: "https://gw", displayLevel: .account)
await t.equal("account chosen, blocked by the key: says which limit stopped it",
              RowDetail.make(for: accountRow, state: .blocked(reading: capHit, resetsAt: nil, scope: .key))?.text,
              "Account · $60 of $200 used · Key limit reached")
let keyOnlyReading = UsageReading(constraints: [BudgetConstraint(scope: .key, spent: 5, limit: 25)],
                                  currencyCode: "USD", fetchedAt: Date())
await t.check("account chosen but not reported: falls back, and says so",
              RowDetail.make(for: accountRow, state: .ready(keyOnlyReading))?.text.hasPrefix("Key limit (no account budget)") == true)
await t.check("account level not available here", !keyOnlyReading.has(.account))
let accountOnly = UsageReading(constraints: [BudgetConstraint(scope: .user, spent: 5, limit: 25)],
                               currencyCode: "USD", fetchedAt: Date())
let keyRow = Provider(displayName: "K", baseURL: "https://gw", displayLevel: .key)
await t.check("key chosen but no key cap: falls back, and says so",
              RowDetail.make(for: keyRow, state: .ready(accountOnly))?.text.hasPrefix("Account (no key limit set)") == true)
let defaultRow = Provider(displayName: "D", baseURL: "https://gw")
await t.equal("new keys default to the account budget", defaultRow.displayLevel, .account)
await t.check("account shown with no suffix when reported",
              RowDetail.make(for: defaultRow, state: .ready(capHit))?.text.hasPrefix("Account · $60 of $200") == true)

await t.group("amount left")
await t.equal("normal: a percentage", Formatting.left(BudgetConstraint(scope: .user, spent: 63, limit: 100)), "37% left")
await t.equal("below 1% with money left: one decimal",
              Formatting.left(BudgetConstraint(scope: .user, spent: 99.58, limit: 100)), "0.4% left")
await t.equal("below 0.05%: two decimals", Formatting.left(BudgetConstraint(scope: .user, spent: 99.96, limit: 100)), "0.04% left")
await t.equal("a few cents of a big budget", Formatting.left(BudgetConstraint(scope: .user, spent: 9999.99, limit: 10000)), "<0.01% left")
await t.equal("just under 1%: still a percentage", Formatting.left(BudgetConstraint(scope: .user, spent: 99.4, limit: 100)), "1% left")
await t.equal("nothing left: 0%", Formatting.left(BudgetConstraint(scope: .user, spent: 100, limit: 100)), "0% left")
await t.equal("over the limit: 0%", Formatting.left(BudgetConstraint(scope: .user, spent: 100.37, limit: 100)), "0% left")
await t.equal("less than half a cent: 0%", Formatting.left(BudgetConstraint(scope: .user, spent: 99.998, limit: 100)), "0% left")

await t.group("home row labels")
await t.equal("member budget reads Account", ConstraintScope.teamMember.shortLabel, "Account")
await t.equal("personal account reads Account", ConstraintScope.user.shortLabel, "Account")
await t.equal("key cap reads Key limit", ConstraintScope.key.shortLabel, "Key limit")

await t.group("every state combination")
func r(_ cs: [BudgetConstraint]) -> UsageReading { UsageReading(constraints: cs, currencyCode: "USD", fetchedAt: Date()) }
let keyCapped = r([BudgetConstraint(scope: .key, spent: 51.12, limit: 50),
                BudgetConstraint(scope: .teamMember, spent: 51.12, limit: 100)])
await t.equal("key capped: the key cap is what blocks", keyCapped.binding?.scope, .key)
await t.check("key capped: blocked by the key", keyCapped.binding?.isExhausted == true)
await t.close("key capped: account room is explained", keyCapped.accountRoomBehindKeyCap?.remaining, 48.88, tolerance: 0.001)
let accountSpent = r([BudgetConstraint(scope: .key, spent: 100, limit: 200),
                      BudgetConstraint(scope: .teamMember, spent: 100.02, limit: 100)])
await t.check("account used up: no 'account has room' note", accountSpent.accountRoomBehindKeyCap == nil)
let bothFine = r([BudgetConstraint(scope: .key, spent: 10, limit: 50),
                  BudgetConstraint(scope: .teamMember, spent: 20, limit: 100)])
await t.check("nothing exhausted: no note", bothFine.accountRoomBehindKeyCap == nil)
await t.equal("not blocked: the tighter of the two", bothFine.binding?.scope, .key)
let personalCapped = r([BudgetConstraint(scope: .key, spent: 5, limit: 5),
                        BudgetConstraint(scope: .user, spent: 5, limit: 25)])
await t.close("personal key over its cap: account room shown", personalCapped.accountRoomBehindKeyCap?.remaining, 20, tolerance: 0.001)

await t.group("API key field: masking")
await t.equal("sk- key keeps prefix and last 4", KeyField.masked("sk-ab-cdefghiwxyz"), "sk-…wxyz")
await t.equal("other formats: first 3 + last 4", KeyField.masked("abcdefghij1234"), "abc…1234")
await t.equal("short keys are fully hidden", KeyField.masked("sk-1234"), "••••")
await t.equal("…also when the mask would give most of them away", KeyField.masked("sk-12345678"), "••••")
await t.equal("spaces and line breaks are trimmed", KeyField.masked("  sk-ab-cdefghiwxyz\n"), "sk-…wxyz")
await t.equal("empty stays empty", KeyField.masked(""), "")

await t.group("API key field: which key Show/Copy use")
await t.check("1 Add, nothing typed: nothing to show or copy", KeyField.activeKey(typed: "", saved: nil) == nil)
await t.equal("2 Add, key pasted: the typed key", KeyField.activeKey(typed: "sk-new-key-1234", saved: nil), "sk-new-key-1234")
await t.equal("3 Edit, saved key: the saved key", KeyField.activeKey(typed: "", saved: "sk-saved-key-9999"), "sk-saved-key-9999")
await t.equal("4 Edit, new key pasted: the NEW key, not the saved one",
              KeyField.activeKey(typed: "sk-new-key-1234", saved: "sk-saved-key-9999"), "sk-new-key-1234")
await t.equal("5 Edit, pasted then cleared: back to the saved key",
              KeyField.activeKey(typed: "   ", saved: "sk-saved-key-9999"), "sk-saved-key-9999")
await t.check("6 Edit, saved key missing: nothing", KeyField.activeKey(typed: "", saved: nil) == nil)
await t.equal("placeholder masks the saved key", KeyField.placeholder(saved: "sk-saved-key-9999", revealed: false, isNew: false), "sk-…9999")
await t.equal("placeholder shows it in full when revealed", KeyField.placeholder(saved: "sk-saved-key-9999", revealed: true, isNew: false), "sk-saved-key-9999")
await t.equal("Add screen prompt", KeyField.placeholder(saved: nil, revealed: false, isNew: true), "Paste your API key")
await t.equal("Edit with no saved key says so", KeyField.placeholder(saved: nil, revealed: false, isNew: false), "No saved key. Paste one")

await t.group("API key field: clipboard")
let board = NSPasteboard(name: NSPasteboard.Name("keyspend-selftest-\(UUID().uuidString)"))
let copyCount = KeyField.copy("sk-test-copy-0001", to: board)
await t.equal("copied text is the key", board.string(forType: .string), "sk-test-copy-0001")
await t.check("marked concealed for clipboard-history apps", board.types?.contains(KeyField.concealedType) == true)
await t.check("cleared after the wait if still ours", KeyField.clearIfUnchanged(copyCount, on: board))
await t.check("…and is then empty", board.string(forType: .string) == nil)
let copyCount2 = KeyField.copy("sk-test-copy-0002", to: board)
board.clearContents(); board.setString("something you copied later", forType: .string)
await t.check("never wipes something copied after it", !KeyField.clearIfUnchanged(copyCount2, on: board))
await t.equal("your later copy survives", board.string(forType: .string), "something you copied later")
board.releaseGlobally()

await t.group("query encoding")
let plusURL = LiteLLMAdapter.endpoint(baseURL: URL(string: "https://gw.test/v1")!, path: "v2/user/info",
                                      query: [URLQueryItem(name: "user_id", value: "a+b@x.com")])
await t.equal("a + in a user id is sent as %2B", plusURL?.absoluteString,
              "https://gw.test/v2/user/info?user_id=a%2Bb@x.com")
let spaceURL = LiteLLMAdapter.endpoint(baseURL: URL(string: "https://gw.test")!, path: "user/info",
                                       query: [URLQueryItem(name: "user_id", value: "a b")])
await t.equal("a space is still sent as %20", spaceURL?.absoluteString, "https://gw.test/user/info?user_id=a%20b")

await t.group("home row detail line")
let rowProvider = Provider(displayName: "Work", baseURL: "https://gw.test")
let spentReading = UsageReading(constraints: [BudgetConstraint(scope: .teamMember, spent: 51, limit: 50)],
                                currencyCode: "USD", fetchedAt: Date())
let blockedLine = RowDetail.make(for: rowProvider, state: .blocked(reading: spentReading, resetsAt: nil, scope: .teamMember))
await t.check("exhausted row: the line is orange", blockedLine?.isWarning == true)
await t.equal("exhausted row: says which budget and how much", blockedLine?.text,
              "Account · $51 of $50 used · Reset date not reported")
let bareBlocked = RowDetail.make(for: rowProvider, state: .blocked(reading: nil, resetsAt: nil, scope: .teamMember))
await t.check("exhausted, nothing read: says Exhausted, in orange",
              bareBlocked?.text == "Exhausted · Reset date not reported" && bareBlocked?.isWarning == true)
let healthyLine = RowDetail.make(for: rowProvider, state: .ready(UsageReading(
    constraints: [BudgetConstraint(scope: .teamMember, spent: 20, limit: 50)], currencyCode: "USD", fetchedAt: Date())))
await t.check("healthy row: the line is grey",
              healthyLine?.text == "Account · $20 of $50 used · Reset date not reported" && healthyLine?.isWarning == false)
let noKeyLine = RowDetail.make(for: rowProvider, state: .unconfigured)
await t.check("no key: says so, in grey",
              noKeyLine?.text == "No key saved. Add one in Settings." && noKeyLine?.isWarning == false)

await t.group("budget alerts")
let alertDefaults = AlertSettings()
await t.equal("defaults are 50, 90 and 100, all on", alertDefaults.levels, [50, 90, 100].map { AlertLevel(percent: $0) })
await t.equal("a percentage is kept between 1 and 100", [0, 250].map { AlertLevel(percent: $0).percent }, [1, 100])
let alertProvider = Provider(displayName: "Work", baseURL: "https://gw.test")
let alertReset = Date(timeIntervalSince1970: 1_800_000_000)
let alertNow = alertReset.addingTimeInterval(-86_400)
func alertState(account: Double, key: Double? = nil, reset: Date? = alertReset) -> ProviderState {
    var budgets = [BudgetConstraint(scope: .user, spent: account, limit: 100, resetsAt: reset)]
    if let key { budgets.append(BudgetConstraint(scope: .key, spent: key, limit: 100, resetsAt: reset)) }
    return .ready(UsageReading(constraints: budgets, currencyCode: "USD", fetchedAt: alertNow))
}
var sentAlerts: [String: SentAlert] = [:]
@MainActor func alertTitle(_ state: ProviderState, _ provider: Provider = alertProvider,
                _ settings: AlertSettings = alertDefaults, now: Date = alertNow) -> String? {
    AlertRules.evaluate(provider, state: state, settings: settings, sent: &sentAlerts, now: now)?.title
}
await t.equal("49% used: no alert", alertTitle(alertState(account: 49)), nil)
await t.equal("50% used: alert", alertTitle(alertState(account: 50)), "Work: 50% used")
await t.equal("the same threshold is announced once", alertTitle(alertState(account: 60)), nil)
await t.equal("an error in between changes nothing", alertTitle(.failed(.network("x"), previous: nil)), nil)
await t.equal("90% used: alert", alertTitle(alertState(account: 91)), "Work: 91% used")
let alertSpent = UsageReading(constraints: [BudgetConstraint(scope: .user, spent: 100, limit: 100, resetsAt: alertReset)],
                              currencyCode: "USD", fetchedAt: alertNow)
let alertBlocked = ProviderState.blocked(reading: alertSpent, resetsAt: alertReset, scope: .user)
await t.equal("100% used: says exhausted", alertTitle(alertBlocked), "Work: budget exhausted")
await t.equal("exhausted is announced once", alertTitle(alertBlocked), nil)
await t.equal("after a reset: quiet", alertTitle(alertState(account: 5)), nil)
await t.equal("then a jump past two thresholds sends one alert", alertTitle(alertState(account: 95)), "Work: 95% used")
await t.equal("new period, already high again: alerts again",
              alertTitle(alertState(account: 95, reset: alertReset.addingTimeInterval(2_592_000)), now: alertReset.addingTimeInterval(60)),
              "Work: 95% used")
sentAlerts = [:]
var alertKeyLevel = alertProvider
alertKeyLevel.displayLevel = .key
await t.equal("Account on the home screen: the account budget counts", alertTitle(alertState(account: 10, key: 60)), nil)
await t.equal("Key limit on the home screen: the key's budget counts",
              alertTitle(alertState(account: 10, key: 60), alertKeyLevel), "Work: 60% used")
await t.equal("switching the level back doesn't repeat it", alertTitle(alertState(account: 10, key: 60)), nil)
let alertKeyBlocked = ProviderState.blocked(reading: UsageReading(constraints: [
    BudgetConstraint(scope: .user, spent: 10, limit: 100), BudgetConstraint(scope: .key, spent: 100, limit: 100),
], currencyCode: "USD", fetchedAt: alertNow), resetsAt: nil, scope: .key)
let alertKeyBody = AlertRules.evaluate(alertProvider, state: alertKeyBlocked, settings: alertDefaults, sent: &sentAlerts, now: alertNow)?.body
await t.equal("another limit ran out: the alert names it", alertKeyBody, "Key limit · $100 of $100 used · Reset date not reported")
_ = alertTitle(alertState(account: 10, key: 0))
await t.equal("and it can alert again after it resets", alertTitle(alertKeyBlocked), "Work: budget exhausted")
sentAlerts = [:]
let alertCustom = AlertSettings(levels: [AlertLevel(percent: 75), AlertLevel(percent: 90, isOn: false), AlertLevel(percent: 100, isOn: false)])
await t.equal("custom threshold: quiet below it", alertTitle(alertState(account: 74), alertProvider, alertCustom), nil)
await t.equal("custom threshold: alerts at it", alertTitle(alertState(account: 75), alertProvider, alertCustom), "Work: 75% used")
await t.equal("a switched-off threshold stays quiet", alertTitle(alertState(account: 95), alertProvider, alertCustom), nil)

let alertSuite = "keyspend-alerts-\(UUID().uuidString)"
let alertStoreDefaults = UserDefaults(suiteName: alertSuite)!
let alertDir = FileManager.default.temporaryDirectory.appendingPathComponent(alertSuite)
let alertStore = await SettingsStore(defaults: alertStoreDefaults, directory: alertDir)
await alertStore.add(alertProvider)
let alertCoordinator = await UsageCoordinator(settings: alertStore)
let alertCount = await MainActor.run {
    var count = 0
    alertCoordinator.onAlert = { _ in count += 1 }
    alertStore.alerts = alertCustom
    alertCoordinator.seed(alertState(account: 80).lastReading!, for: alertProvider.id)
    alertCoordinator.seed(alertState(account: 81).lastReading!, for: alertProvider.id)
    return count
}
await t.equal("a fresh result alerts once", alertCount, 1)
let alertStore2 = await SettingsStore(defaults: alertStoreDefaults, directory: alertDir)
await t.equal("thresholds survive a relaunch", await alertStore2.alerts, alertCustom)
let alertCoordinator2 = await UsageCoordinator(settings: alertStore2)
let alertCount2 = await MainActor.run {
    var count = 0
    alertCoordinator2.onAlert = { _ in count += 1 }
    alertCoordinator2.seed(alertState(account: 82).lastReading!, for: alertProvider.id)
    return count
}
await t.equal("a relaunch doesn't repeat an alert", alertCount2, 0)
alertStoreDefaults.removePersistentDomain(forName: alertSuite)
try? FileManager.default.removeItem(at: alertDir)

await t.group("subscriptions")
func claudeReply(_ text: String, isError: Bool = false) -> Data {
    try! JSONSerialization.data(withJSONObject: ["result": text, "is_error": isError])
}
func failure(_ work: () throws -> UsageReading) -> ProviderError? {
    do { _ = try work(); return nil } catch { return error as? ProviderError }
}
let subNow = ISO8601DateFormatter().date(from: "2026-12-22T10:00:00Z")!
let claudeBoth = """
    You are currently using your subscription to power your Claude Code usage

    Current session: 8% used · resets Dec 22 at 5:40pm (Asia/Calcutta)
    Current week (all models): 46% used · resets Dec 24 at 1:30am (Asia/Calcutta)
    Current week (Opus): 100% used · resets Dec 24 at 1:30am (Asia/Calcutta)
    """
let claudeReading = try ClaudeSubscription.parse(claudeReply(claudeBoth), now: subNow)
await t.equal("Claude: both limits are read", claudeReading.constraints.map(\.windowName), ["5-hour", "Weekly"])
await t.equal("Claude: percentages", claudeReading.constraints.map(\.spent), [8, 46])
await t.equal("Claude: reset time in the stated time zone", claudeReading.constraints[0].resetsAt,
              ISO8601DateFormatter().date(from: "2026-12-22T12:10:00Z"))
await t.check("Claude: a single model's limit doesn't block", claudeReading.binding?.isExhausted == false)
await t.equal("the limit that runs out first leads", claudeReading.binding?.windowName, "Weekly")
let claudeWeekOnly = try ClaudeSubscription.parse(claudeReply("Current week (all models): 3% used"), now: subNow)
await t.equal("Claude: only a weekly limit", claudeWeekOnly.constraints.map(\.windowName), ["Weekly"])
await t.check("Claude: no reset time is not guessed", claudeWeekOnly.constraints[0].resetsAt == nil)
let newYear = try ClaudeSubscription.parse(
    claudeReply("Current week (all models): 3% used · resets Jan 2 at 1am (UTC)"), now: subNow)
await t.equal("Claude: a reset after New Year is next year", newYear.constraints[0].resetsAt,
              ISO8601DateFormatter().date(from: "2027-01-02T01:00:00Z"))
await t.equal("Claude: signed out", failure { try ClaudeSubscription.parse(claudeReply("Estimated cost: $0.0000")) },
              .signedOut("Claude Code"))
await t.equal("Claude: new wording is unreadable, not a number",
              failure { try ClaudeSubscription.parse(claudeReply("Current session: lots left")) }, .toolUnreadable("Claude Code"))
await t.equal("Claude: garbage is unreadable", failure { try ClaudeSubscription.parse(Data("oops".utf8)) }, .toolUnreadable("Claude Code"))

func codexReply(_ limits: String) -> Data {
    Data("{\"id\":1,\"result\":{}}\n{\"method\":\"skills/changed\"}\n{\"id\":2,\"result\":{\"rateLimits\":\(limits)}}\n".utf8)
}
let codexDaily = try CodexSubscription.parse(codexReply(
    #"{"primary":{"usedPercent":12,"windowDurationMins":1440,"resetsAt":1798024302},"secondary":null}"#), now: subNow)
await t.equal("Codex: one daily limit", codexDaily.constraints.map(\.windowName), ["Daily"])
await t.equal("Codex: reset time", codexDaily.constraints[0].resetsAt, Date(timeIntervalSince1970: 1_798_024_302))
let codexBoth = try CodexSubscription.parse(codexReply(
    #"{"primary":{"usedPercent":100,"windowDurationMins":300,"resetsAt":1797960000},"secondary":{"usedPercent":20,"windowDurationMins":10080,"resetsAt":1798400000}}"#), now: subNow)
await t.equal("Codex: 5-hour and weekly limits", codexBoth.constraints.map(\.windowName), ["5-hour", "Weekly"])
await t.equal("Codex: signed out", failure { try CodexSubscription.parse(Data(
    #"{"id":2,"error":{"code":-32600,"message":"codex account authentication required to read rate limits"}}"#.utf8)) }, .signedOut("Codex"))
await t.equal("Codex: no answer is unreadable", failure { try CodexSubscription.parse(Data()) }, .toolUnreadable("Codex"))

let claudeProvider = Provider(displayName: "Claude", baseURL: "", adapter: .claude)
let claudeLine = RowDetail.make(for: claudeProvider, state: .ready(claudeReading))
await t.check("row shows every limit, the 5-hour one with its reset time first",
              claudeLine?.text.hasPrefix("5-hour 8% used, resets ") == true && claudeLine?.text.hasSuffix(" · Weekly 46%") == true)
let weekGone = UsageReading(constraints: [
    .window(.shortWindow, name: "5-hour", percentUsed: 8, resetsAt: subNow.addingTimeInterval(3600)),
    .window(.longWindow, name: "Weekly", percentUsed: 100, resetsAt: subNow.addingTimeInterval(86_400 * 3)),
], currencyCode: nil, fetchedAt: subNow)
let weekGoneLine = RowDetail.make(for: Provider(displayName: "Claude", baseURL: "", adapter: .claude),
                                  state: .blocked(reading: weekGone, resetsAt: nil, scope: .longWindow))?.text
await t.check("a used-up weekly limit goes first",
              weekGoneLine?.hasPrefix("Weekly limit reached, resets ") == true && weekGoneLine?.hasSuffix(" · 5-hour 8%") == true)
let codexProvider = Provider(displayName: "Codex", baseURL: "", adapter: .codex)
let codexLine = RowDetail.make(for: codexProvider, state: .blocked(reading: codexBoth, resetsAt: nil, scope: .shortWindow))
await t.check("row says which limit is reached", codexLine?.text.hasPrefix("5-hour limit reached") == true && codexLine?.isWarning == true)

var subSent: [String: SentAlert] = [:]
@MainActor func subAlerts(_ short: Double, _ long: Double) -> [String] {
    let reading = UsageReading(constraints: [
        .window(.shortWindow, name: "5-hour", percentUsed: short, resetsAt: subNow.addingTimeInterval(3600)),
        .window(.longWindow, name: "Weekly", percentUsed: long, resetsAt: subNow.addingTimeInterval(86_400 * 3)),
    ], currencyCode: nil, fetchedAt: subNow)
    return AlertRules.evaluateAll(claudeProvider, state: .ready(reading), settings: AlertSettings(), sent: &subSent, now: subNow).map(\.title)
}
await t.equal("alerts: each limit on its own", subAlerts(55, 91), ["Claude: 5-hour limit 55% used", "Claude: Weekly limit 91% used"])
await t.equal("alerts: once per threshold", subAlerts(60, 92), [])
await t.equal("alerts: a limit reached", subAlerts(100, 93), ["Claude: 5-hour limit reached"])
await t.equal("alerts: quiet after it resets", subAlerts(2, 93), [])
await t.equal("alerts: then again", subAlerts(50, 93), ["Claude: 5-hour limit 50% used"])

let resetNotice = AlertRules.resetNotice(claudeProvider, state: .ready(claudeReading), settings: AlertSettings(), now: subNow)
await t.equal("5-hour reset: planned for the reset time", resetNotice?.date, claudeReading.constraints[0].resetsAt)
await t.equal("5-hour reset: says so", resetNotice?.alert.title, "Claude: 5-hour limit has reset")
await t.check("5-hour reset: also after it was used up", AlertRules.resetNotice(
    codexProvider, state: .blocked(reading: codexBoth, resetsAt: nil, scope: .shortWindow), settings: AlertSettings(), now: subNow) != nil)
await t.check("5-hour reset: nothing for a plan without that limit", AlertRules.resetNotice(
    codexProvider, state: .ready(codexDaily), settings: AlertSettings(), now: subNow) == nil)
var noResetNotice = AlertSettings(); noResetNotice.fiveHourReset = false
await t.check("5-hour reset: can be switched off", AlertRules.resetNotice(
    claudeProvider, state: .ready(claudeReading), settings: noResetNotice, now: subNow) == nil)

struct FakeSubscription: SubscriptionSource {
    let result: Result<UsageReading, ProviderError>
    func fetchLimits() async throws -> UsageReading { try result.get() }
}
let subSuite = "keyspend-subs-\(UUID().uuidString)"
let subDefaults = UserDefaults(suiteName: subSuite)!
let subDir = FileManager.default.temporaryDirectory.appendingPathComponent(subSuite)
let subStore = SettingsStore(defaults: subDefaults, directory: subDir)
let subClaude = subStore.addSubscription(.claude)
let subCodex = subStore.addSubscription(.codex)
subStore.addSubscription(.claude)
await t.equal("a subscription is added once", subStore.providers.count, 2)
await t.check("subscriptions don't use up key slots", subStore.keyProviders.isEmpty)
let subCoordinator = UsageCoordinator(settings: subStore) { provider in
    provider.adapter == .claude ? FakeSubscription(result: .success(claudeReading)) : FakeSubscription(result: .failure(.toolMissing("Codex")))
}
await subCoordinator.refreshAll()
await t.equal("read without a key or address", subCoordinator.state(for: subClaude), .ready(claudeReading))
await t.equal("one missing tool doesn't affect the other", subCoordinator.state(for: subCodex), .failed(.toolMissing("Codex"), previous: nil))
let subNoReset = UsageReading(constraints: [.window(.shortWindow, name: "5-hour", percentUsed: 100, resetsAt: nil)],
                              currencyCode: nil, fetchedAt: Date())
subCoordinator.seed(subNoReset, for: subClaude.id)
await t.check("reached, no reset time: checked again next time", subCoordinator.suppressionLifts(for: subClaude.id) == nil)
await t.check("and no reset date is made up", SettingsStore(defaults: subDefaults, directory: subDir).providers.count == 2
              && UsageCoordinator(settings: subStore).state(for: subClaude).lastReading?.constraints.first?.resetsAt == nil)
await t.equal("Claude: the account is read", ClaudeSubscription.parseAccount(Data(#"{"loggedIn":true,"email":"a@b.test"}"#.utf8)), "a@b.test")
await t.equal("Claude: signed out has no account", ClaudeSubscription.parseAccount(Data(#"{"loggedIn":false}"#.utf8)), nil)
await t.equal("one account: just the plan's name", subCoordinator.title(for: subClaude), "Claude")
let subSecond = subStore.addSubscription(.claude, profile: ".claude-2")
await t.check("a second account is its own entry", subSecond.id != subClaude.id && subStore.subscription(.claude)?.id == subClaude.id)
await t.equal("two accounts: named by folder at first", subCoordinator.title(for: subSecond), "Claude · ~/.claude-2")
subCoordinator.seed(UsageReading(constraints: claudeReading.constraints, currencyCode: nil, fetchedAt: Date(), account: "a@b.test"), for: subSecond.id)
await t.equal("then by account", subCoordinator.title(for: subSecond), "Claude · a@b.test")
await t.equal("the account's folder survives a relaunch",
              SettingsStore(defaults: subDefaults, directory: subDir).providers.last?.profile, ".claude-2")
subDefaults.removePersistentDomain(forName: subSuite)
try? FileManager.default.removeItem(at: subDir)

await t.group("prepaid balances")
func balanceOf(_ kind: AdapterKind) async -> Result<UsageReading, ProviderError> {
    let provider = Provider(displayName: kind.label, baseURL: "https://elsewhere.test", adapter: kind)
    do {
        return .success(try await AdapterFactory.gateway(for: kind, session: gw)
            .fetchUsage(baseURL: try provider.validatedBaseURL(), apiKey: Redacted("k")))
    } catch { return .failure(error as? ProviderError ?? .network("")) }
}
GatewayMock.set("openrouter.ai", "/api/v1/key", 200, #"{"data":{"limit":20,"limit_remaining":5,"limit_reset":"monthly","usage":90}}"#)
GatewayMock.set("openrouter.ai", "/api/v1/credits", 200, #"{"data":{"total_credits":100,"total_usage":90}}"#)
GatewayMock.set("api.deepseek.com", "/user/balance", 200, #"{"is_available":true,"balance_infos":[{"currency":"USD","total_balance":"0.00"},{"currency":"CNY","total_balance":"80.50"}]}"#)
GatewayMock.set("api.moonshot.ai", "/v1/users/me/balance", 200, #"{"code":0,"data":{"available_balance":49.58}}"#)
GatewayMock.set("ai-gateway.vercel.sh", "/v1/credits", 200, #"{"balance":"3.25","total_used":"12.5"}"#)
let orReading = try? await balanceOf(.openrouter).get()
await t.equal("OpenRouter: use since the last reset, not all-time", orReading?.constraints.first?.spent, 15)
await t.equal("OpenRouter: credits left", orReading?.balance?.amount, 10)
let orProvider = Provider(displayName: "OpenRouter", baseURL: "", adapter: .openrouter, displayLevel: .key)
await t.equal("OpenRouter: row", orReading.flatMap { RowDetail.make(for: orProvider, state: .ready($0))?.text },
              "Key limit · $15 of $20 used · Resets monthly · Balance $10.00")
GatewayMock.set("openrouter.ai", "/api/v1/key", 200, #"{"data":{"limit":null,"limit_remaining":null,"usage":90}}"#)
GatewayMock.set("openrouter.ai", "/api/v1/credits", 403, "{}")
let orPlain = try? await balanceOf(.openrouter).get()
await t.check("OpenRouter: no limit and no credit access is still a working key", orPlain != nil && orPlain?.balance == nil && orPlain?.constraints.isEmpty == true)
await t.equal("DeepSeek: the funded currency", try? await balanceOf(.deepseek).get().balance, Balance(amount: 80.5, currency: "CNY"))
await t.equal("Kimi", try? await balanceOf(.kimi).get().balance, Balance(amount: 49.58, currency: "USD"))
let vercelReading = try? await balanceOf(.vercel).get()
await t.equal("Vercel", vercelReading?.balance, Balance(amount: 3.25, currency: "USD", used: 12.5))
GatewayMock.set("api.moonshot.ai", "/v1/users/me/balance", 401, #"{"error":"who@example.com"}"#)
await t.equal("a refused key", await balanceOf(.kimi), .failure(.unauthorized))
GatewayMock.set("api.moonshot.ai", "/v1/users/me/balance", 200, #"{"data":{}}"#)
await t.check("no balance in the reply is an error, not zero", (try? await balanceOf(.kimi).get()) == nil)
await t.check("a key only goes to its own service", GatewayMock.calls("elsewhere.test").isEmpty)
await t.equal("money keeps its currency", [Formatting.money(12.4, "USD"), Formatting.money(80, "CNY"), Formatting.money(-1, "EUR")], ["$12.40", "¥80.00", "-1.00 EUR"])

let balProvider = Provider(displayName: "Vercel", baseURL: "", adapter: .vercel)
var balSent: [String: SentAlert] = [:]
@MainActor func balAlerts(_ amount: Double, _ settings: AlertSettings = AlertSettings()) -> [String] {
    let state = ProviderState.ready(UsageReading(constraints: [], currencyCode: "USD", fetchedAt: Date(), balance: Balance(amount: amount, currency: "USD")))
    return AlertRules.evaluateAll(balProvider, state: state, settings: settings, sent: &balSent).map(\.title)
}
await t.equal("low balance: quiet at the amount", balAlerts(5), [])
await t.equal("low balance: alerts below it", balAlerts(4.99), ["Vercel: $4.99 left"])
await t.equal("low balance: once", balAlerts(3), [])
await t.equal("low balance: again after a top-up", balAlerts(50) + balAlerts(1), ["Vercel: $1.00 left"])
var balOff = AlertSettings(); balOff.lowBalance.isOn = false
balSent = [:]
await t.equal("low balance: can be switched off", balAlerts(1, balOff), [])
await t.equal("alert settings saved before balances still load",
              try? JSONDecoder().decode(AlertSettings.self, from: Data(#"{"levels":[{"percent":70,"isOn":true}]}"#.utf8)),
              AlertSettings(levels: [AlertLevel(percent: 70)]))

await t.group("ready for any gateway")
await t.equal("a number that isn't one is no number", ["NaN", "inf", "-Infinity"].flatMap {
    LiteLLMAdapter.constraints(fromKeyInfo: ["info": ["max_budget": $0, "spend": "1"]])
}, [])
await t.equal("explicit nulls are no budget", LiteLLMAdapter.constraints(
    fromUserInfoV2: object(#"{"user_id":"me","spend":1,"max_budget":null,"budget_duration":null}"#), expectedUserID: "me"), [])
await t.equal("a team id is encoded once", LiteLLMAdapter.endpoint(
    baseURL: URL(string: "https://gw.test/v1")!, path: "team/a b/members/me")?.absoluteString, "https://gw.test/team/a%20b/members/me")
await t.equal("other metadata lists aren't budget layers", LiteLLMAdapter.constraints(
    fromBudgetLayers: object(#"{"metadata":{"a":{"layers":[{"name":"x"}]},"b":"text"}}"#)), nil)
await t.equal("debug dump: a key or address inside a sentence is removed",
              DebugDump.scrub(["note": "bad key sk-test-12345", "who": "ask a.b@example.com"]) as? [String: String],
              ["note": "bad key sk-<redacted>", "who": "<redacted>"])
FeedMock.body = #"{"version":"9.0","url":"file:///Applications/Other.app"}"#
await t.equal("update link: only https is offered", await UpdateCheck.fetch(feed: URL(string: "https://feed.test/latest.json")!, session: feedSession),
              UpdateInfo(version: "9.0"))

await t.group("one gateway's refusal stays with that gateway")
let refusedKeyInfo = #"{"info":{"spend":1,"max_budget":50,"user_id":"shared-id","team_id":null}}"#
GatewayMock.set("strict.test", "/key/info", 200, refusedKeyInfo)
GatewayMock.set("strict.test", "/v2/user/info", 403, "{}")
GatewayMock.set("strict.test", "/user/info", 403, "{}")
GatewayMock.set("open.test", "/key/info", 200, refusedKeyInfo)
GatewayMock.set("open.test", "/user/info", 200, #"{"user_id":"shared-id","user_info":{"user_id":"shared-id","spend":20,"max_budget":25}}"#)
let strictRead = try? await e2e.fetchUsage(baseURL: URL(string: "https://strict.test")!, apiKey: key)
await t.check("the refusing gateway: partial", strictRead?.viewIsPartial == true)
let openRead = try? await e2e.fetchUsage(baseURL: URL(string: "https://open.test")!, apiKey: key)
await t.equal("another gateway with the same user id is still asked", openRead?.binding?.scope, .user)
await t.check("…and isn't marked partial", openRead?.viewIsPartial == false)

await t.group("reset wording")
let monthlyKey = BudgetConstraint(scope: .key, spent: 20, limit: 20, periodLabel: "monthly")
let monthlyRead = UsageReading(constraints: [monthlyKey], currencyCode: "USD", fetchedAt: Date())
await t.equal("a used-up OpenRouter key keeps its reset period",
              RowDetail.make(for: orProvider, state: .blocked(reading: monthlyRead, resetsAt: nil, scope: .key))?.text,
              "Key limit · $20 of $20 used · Resets monthly")
var monthlySent: [String: SentAlert] = [:]
await t.equal("…and so does its alert",
              AlertRules.evaluate(orProvider, state: .blocked(reading: monthlyRead, resetsAt: nil, scope: .key),
                                  settings: AlertSettings(), sent: &monthlySent)?.body,
              "Key limit · $20 of $20 used · Resets monthly")

await t.group("balance without a used amount")
await t.equal("says that nothing is missing",
              RowDetail.make(for: Provider(displayName: "Kimi", baseURL: "", adapter: .kimi, displayLevel: .key),
                             state: .ready(UsageReading(constraints: [], currencyCode: "USD", fetchedAt: Date(),
                                                        balance: Balance(amount: 49.5, currency: "USD"))))?.text,
              "Prepaid balance · no limit or reset date")

await t.group("keys other than sk-")
await t.check("a Vercel key is removed", !Sanitizer.clean("bad key vck_AbCdEf123456").contains("AbCdEf"))
await t.check("a bearer value is removed", !Sanitizer.clean("got Authorization: Bearer AbCdEf.123456").contains("AbCdEf"))
await t.check("a signed token is removed", !Sanitizer.clean("token eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.c2ln").contains("eyJ"))
await t.equal("ordinary words stay", Sanitizer.clean("The bearer of this key is unknown"), "The bearer of this key is unknown")
var dumped = ""
dump(Redacted("sk-super-secret-value"), to: &dumped)
await t.check("dump() hides the value too", !dumped.contains("super-secret"))

await t.group("keys stay where they belong")
for address in ["https://me:secret@gw.test", "https://gw.test/?key=abc", "https://gw.test/#abc"] {
    let problem: ProviderError?
    do { _ = try Provider(displayName: "x", baseURL: address).validatedBaseURL(); problem = nil } catch { problem = error as? ProviderError }
    await t.equal("address with extra parts refused: \(address)", problem, .addressHasExtras)
}
await t.check("a plain address with a path is fine", (try? Provider(displayName: "x", baseURL: "https://gw.test/litellm/v1").validatedBaseURL()) != nil)
await t.check("a key in the name is noticed", KeyField.containsKey("sk-abcdefghijklmnop1234"))
await t.check("…also a Vercel key in an address", KeyField.containsKey("https://gw.test/vck_abcdefghijklmnop1234"))
await t.check("…also the typed key, whatever its format", KeyField.containsKey("Work custom-key-99", typedKey: " custom-key-99 "))
await t.check("ordinary names and addresses pass",
              !KeyField.containsKey("Work", typedKey: "sk-abcdefghijklmnop1234") && !KeyField.containsKey("https://task-gateway.example.com"))
let localBoard = NSPasteboard.withUniqueName()
KeyField.copy("sk-abcdefghijklmnop1234", to: localBoard)
await t.equal("a copied key can be pasted", localBoard.string(forType: .string), "sk-abcdefghijklmnop1234")
await t.check("…and is marked concealed", localBoard.types?.contains(KeyField.concealedType) == true)
localBoard.releaseGlobally()
GatewayMock.set("moved.test", "/key/info", 302, "")
var movedError: ProviderError?
do { _ = try await e2e.fetchUsage(baseURL: URL(string: "https://moved.test")!, apiKey: key) } catch { movedError = error as? ProviderError }
await t.equal("a forwarding address is named, not called a bad key", movedError, .redirected)
GatewayMock.set("echo.test", "/key/info", 500, #"{"error":"no such key: custom-key-99"}"#)
var echoed: ProviderError?
do { _ = try await e2e.fetchUsage(baseURL: URL(string: "https://echo.test")!, apiKey: Redacted("custom-key-99")) } catch { echoed = error as? ProviderError }
await t.check("a key of any format is removed from error text",
              echoed.map { "\($0)".contains("no such key") && !"\($0)".contains("custom-key-99") } == true)

await t.group("a removed key never stays behind")
final class FlakyDelete: @unchecked Sendable {
    let lock = NSLock()
    var isLocked = true, deleted: [UUID] = []
    func callAsFunction(_ id: UUID) throws {
        try lock.withLock {
            if isLocked { throw ProviderError.keychainUnavailable }
            deleted.append(id)
        }
    }
    func unlock() { lock.withLock { isLocked = false } }
}
let flaky = FlakyDelete()
let removalSuite = "keyspend-removals-\(UUID().uuidString)"
let removalDefaults = UserDefaults(suiteName: removalSuite)!
let removalDir = FileManager.default.temporaryDirectory.appendingPathComponent(removalSuite)
let removalStore = SettingsStore(defaults: removalDefaults, directory: removalDir, deleteKey: { try flaky($0) })
let removedEntry = Provider(displayName: "Gone", baseURL: "https://gw.test")
removalStore.add(removedEntry)
removalStore.remove(id: removedEntry.id)
await removalStore.finishRemovals()
await t.equal("a locked Keychain: nothing deleted yet", flaky.deleted, [])
flaky.unlock()
await SettingsStore(defaults: removalDefaults, directory: removalDir, deleteKey: { try flaky($0) }).finishRemovals()
await t.check("deleted at the next launch", flaky.deleted.contains(removedEntry.id))
let deletedCount = flaky.deleted.count
await removalStore.finishRemovals()
await t.equal("…and only once", flaky.deleted.count, deletedCount)
removalDefaults.removePersistentDomain(forName: removalSuite)
try? FileManager.default.removeItem(at: removalDir)

await t.finish()
