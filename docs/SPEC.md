# KeySpend behaviour spec

Every rule, fallback, cache and timer in the app, so a change can be checked
against what it is meant to do.

- **The code is the reference.** Where this document and `macos/Sources/`
  disagree, the code wins and this document gets fixed.
- **Rule IDs** (`REF-4`, `PAR-7`, …) are quoted in code reviews. Keep an ID when
  you edit a rule; add new IDs at the end of a section.

---

## 1. Ground rules (GR)

| ID | Rule |
|----|------|
| GR-1 | **Read-only.** Never sends prompts, never changes keys or budgets. |
| GR-2 | **No telemetry.** Talks only to user-configured gateways, plus the optional update feed baked in at build time. A tracked subscription is read by running the user's own Claude Code or Codex, which contacts its own service (SUB-1). |
| GR-3 | **Events, plus one timer.** Refreshes happen on the events in REF-1. The only timer is the 15-minute alert check (ALR-7), and it runs only while an alert threshold is on. |
| GR-4 | **Don't invent data.** No limit reported → "No limit", not "0 left". No reset date → say so, except the one marked estimate in REF-13. Currency only when the provider states it. |
| GR-5 | **Secrets live only in the OS secret store** and in memory. Never in files, URLs, logs or the UI unless the user presses Show. |
| GR-6 | **Everything shown or written passes the sanitizer** (PRV-2) when it can contain provider text. |
| GR-7 | **One provider failing never blanks another.** Each result is applied to its own row. |
| GR-8 | **The UI never waits on the network or the secret store.** Cached numbers show at once; work happens off the UI thread. |

---

## 2. Data model (DM)

Source: `macos/Sources/KeySpendKit/Provider.swift`, `Models.swift`.

### Provider

| ID | Rule |
|----|------|
| DM-1 | Fields: `id` (UUID), `displayName`, `baseURL` (string as typed), `adapter` (`litellm`, `openrouter`, `deepseek`, `kimi`, `vercel`, or the subscriptions `claude` and `codex`), `profile` (SUB-10), `displayLevel` (`account` \| `key`, default `account`). **The API key is not a field**: it lives in the secret store under `id`, so renaming never orphans it. |
| DM-2 | Tolerant decoding: missing `baseURL` → `""`; missing or unknown `adapter` → `litellm`; missing or unknown `displayLevel` (including the briefly offered `limiting`) → `account`. A list saved by a newer version still loads. |
| DM-3 | Soft cap of **10** providers: the Add buttons disable at 10. Lists already over 10 still load (dropping a user's entry is worse). |
| DM-4 | URL validation (`validatedBaseURL`): trim whitespace; empty, unparseable, or no scheme or host → `badBaseURL`; scheme other than `https` → `insecureBaseURL`; a user name, password, query or fragment → `addressHasExtras` (it may hold a secret, and the address is saved in a plain file). A prepaid service's address is fixed. The URL is used as typed (a trailing `/v1` is handled in NET-1). |

### Budget constraint

| ID | Rule |
|----|------|
| DM-5 | Scopes: `key`, `user`, `team`, `teamMember`, `unknown`. Tie priority (lower wins): teamMember 0, user 1, key 2, team 3, unknown 4. |
| DM-6 | Short labels (home row): teamMember and user → "Account", key → "Key limit", team → "Team pool", unknown → "Budget". Long labels (detail screen): key "Limit on this key", user "Account budget", team "Shared team pool", teamMember "Your budget", unknown "Budget". |
| DM-7 | Fields: `scope`, `spent` (number), `limit` (number or none), `resetsAt` (date or none), `periodLabel` (e.g. "30d"), `resetIsEstimate` (bool; stored only when true, so older saved readings load as false). |
| DM-8 | `remaining` = max(0, limit − spent), or none when there is no limit. `fractionUsed` = clamp(spent / limit, 0…1) when limit > 0, else none. `isExhausted` = limit present and spent ≥ limit. |

### Reading

| ID | Rule |
|----|------|
| DM-9 | A reading is one refresh's result: `constraints`, `currencyCode` (LiteLLM: always "USD"), `fetchedAt`, `viewIsPartial`, `partialReason`, `owner` (userID, teamID, checkedAt, keyCapped). `keyCapped` = the full check found a key constraint with a limit; an owner saved without it reads as **true**. |
| DM-10 | Readings saved by older builds must still decode: missing optional fields default, unknown fields are ignored. |

### Provider state

| ID | Rule |
|----|------|
| DM-11 | States: `unconfigured` (no key saved), `idle` (nothing read yet), `refreshing(previous reading?)`, `ready(reading)`, `blocked(reading?, resetsAt?, scope)`, `failed(error, previous reading?)`. |
| DM-12 | "Last reading" = the reading inside ready, blocked, refreshing or failed; none for idle and unconfigured. |

### Errors and their texts

| ID | Error | Full message (`displayMessage`) | Row message (`shortMessage`) |
|----|-------|------|------|
| DM-13 | notConfigured | Not set up yet. | (full) |
| | badBaseURL | That server address isn't valid. | (full) |
| | insecureBaseURL | The server address must start with https://. | (full) |
| | addressHasExtras | Enter only the server address, without a sign-in or anything after “?” or “#”. | Server address has extra parts |
| | redirected | This address forwards to another one. Enter the address it leads to. | Address forwards elsewhere |
| | unauthorized | The server didn't accept this key. Paste a current one. | Key not valid |
| | forbidden | This key isn't allowed to read usage. | Key can't read usage |
| | rateLimited | The server is busy. Trying again shortly. | Busy, trying again soon |
| | server(status, message) | Server error {status}: {sanitized message}, or "Server error {status}." | Server error {status} |
| | network(detail) | Couldn't reach the server. {sanitized detail} | Can't reach server |
| | decoding(detail) | The server sent an unexpected reply. {sanitized detail} | (full) |
| | keychainUnavailable | KeySpend isn't allowed to read its keys from Keychain. Click Allow at the top of the panel, then choose Always Allow. | Waiting for Keychain access |
| | keychainLocked | Keychain was locked. KeySpend will try again on the next refresh. | Keychain locked, retrying soon |
| | budgetExceeded(scope, spent, limit) | {scope long label} is exhausted. AI requests will fail until it resets or is raised. | Budget exhausted |

---

## 3. Budget selection (BUD)

Source: `Models.swift` (`UsageReading`). Pure functions; the Mac self-test
covers each one.

| ID | Rule |
|----|------|
| BUD-1 | **Binding** (the limit that stops you first): among constraints **with a limit**, the minimum by: (a) `remaining`, but two remainings within **0.005** count as equal (gateway float noise, e.g. 13.533033755 vs 13.533033754999998); then (b) the higher `fractionUsed` wins, if they differ by ≥ **0.0001**; then (c) tie priority (DM-5). None if no constraint has a limit. |
| BUD-2 | **Shown** for a display level: among constraints with a limit, `account` → the first `teamMember`, else the first `user`; `key` → the first `key`. If that doesn't exist, fall back to the binding (BUD-1). |
| BUD-3 | **Has(level)**: `account` → some teamMember or user with a limit; `key` → some key with a limit. |
| BUD-4 | **Other limits** (detail screen): constraints with a limit that aren't the shown one. The shared `team` pool only appears once it is **≥ 90 % used**. Sorted by remaining, smallest first (none = infinity). |
| BUD-5 | **Account room behind key cap**: only when the binding is the `key` scope and exhausted, the first teamMember or user constraint with a limit and remaining > 0.005. Otherwise none (if the account itself ran out, every key stops). |
| BUD-6 | **Carry forward**: only when the new reading is partial and a previous reading exists, add the previous reading's constraints whose scope is **not `key`** and not already in the new reading. The result stays partial. A complete reading is never padded; the key's own budget is always the fresh one. |

---

## 4. Refresh policy (REF)

Source: `UsageCoordinator.swift`, `AppModel.swift`, `PanelView.swift`.

### When refreshes happen

| ID | Trigger | Call |
|----|---------|------|
| REF-1a | App launch | refreshAll (max age 60 s) |
| REF-1b | Wake from sleep, or screen/session unlock | wait **5 s** (network comes back), then refreshAll (max age 60 s) |
| REF-1c | Panel opened | let the UI draw the cached state first (yield one render), then refreshAll(**max age 5 s**) |
| REF-1d | Refresh button | refreshAll(**force**) |
| REF-1e | Secret-store banner's **Allow** | refreshAll(force) |
| REF-1f | Save in the editor | single refresh(force), or *seed* with the test result (EDT-14) |
| REF-1h | Every **15 minutes** while an alert threshold is on (ALR-7) | refreshAll (max age 60 s) |
| REF-1g | *(Removed: every capped key does the full check, REF-11, so a key level never lacks the cap.)* | — |

Launch = `AppModel.init`; wake = `NSWorkspace.didWakeNotification`;
unlock = distributed `com.apple.screenIsUnlocked`; panel open = any
`NSWindow.didBecomeKeyNotification`.

### refreshAll

| ID | Rule |
|----|------|
| REF-2 | If a refreshAll is already running, the new call is **dropped** (not queued). |
| REF-3 | With force, first clear the secret store's refusal memory (KEY-5), so the OS may ask again. |
| REF-4 | Set `isRefreshing`. When it finishes, set `lastRefreshed` = now, even if no provider needed fetching. |
| REF-5 | For each provider, *prepare* (REF-6). Providers that need fetching run **concurrently**. Results are applied one by one (REF-9). |
| REF-6 | **Prepare**, rules in order: (1) not forced and suppressed until a future time → skip; (2) already in flight → skip; (3) not forced and the state is `failed(keychainUnavailable)` → skip (don't re-prompt every refresh); (4) not forced, the state is **`ready`** and its reading is younger than max age → skip. Only `ready` is skipped this way: blocked-but-due, failed and idle rows always fetch. (5) The URL fails validation → set `failed(that error)` without fetching. (6) Otherwise fetch, passing the cached key, the current generation, and the remembered owner (REF-11). |
| REF-7 | When a fetch starts, show `refreshing(previous)` over the last reading, **except** for a row in `failed`: it keeps showing its error, so a dead key never flashes its last good number. |
| REF-8 | **Fetch job** (off the UI thread): use the cached key, or load it from the secret store on a **dedicated serial queue** (a prompt can block that thread, and other rows keep refreshing). Store locked → `keychainLocked` (retried next refresh). Any other store failure → `keychainUnavailable` ("refused or unreadable" is not "no key"). No key or empty key → `notConfigured`. Then call the adapter with the remembered owner. Non-provider errors become `network(description)`. |
| REF-9 | **Apply**: discard the result if the provider's generation changed or the provider was removed meanwhile. Cache the loaded key in memory. Then: **notConfigured** → `unconfigured`. **Success** → carry forward from the last reading (BUD-6), save it to the readings cache; binding exhausted → suppress (REF-12) and `blocked(reading, binding.resetsAt, binding.scope)`; otherwise clear suppression and set `ready`. **budgetExceeded(scope, spent, limit)** → see REF-10. **unauthorized** → delete the cached reading and set `failed(unauthorized, previous: none)`: a deleted key's numbers mean nothing, and after a relaunch it shows "Checking…", not a stale percentage. **Any other error** → `failed(error, previous: last reading)`: a stale number with its age beats nothing. |
| REF-10 | **Refusal as a reading**: look for a known reset date in the previous reading (the same scope with a reset date, else the previous binding if it has one). Without one, use the **1st of next month, 00:00 UTC**, marked as an estimate. If the refusal included a limit, build a reading with one constraint (scope, spent = refusal's spent or the limit, limit, reset, estimate flag, previous currency, now); otherwise keep the previous reading. Save it if there is one, suppress until the reset, and set `blocked`. |
| REF-11 | **Remembered owner**: the user and team from `/key/info` are reused for **24 h** from their `checkedAt`. Not reused when forced, missing, or **keyCapped** (the key's cap is only in `/key/info` and may run out first, so such keys always do the full check). Light-path readings keep the original `checkedAt`, so a full check still happens daily. |
| REF-12 | **Suppression (exhausted keys)**: re-check at min(reset date, or the 1st of next month 00:00 UTC if unknown; last check + **24 h**). A monthly reset shows straight away, and an admin raising a limit mid-month shows within a day. The check happens at the next event, or 15-minute alert check, after that time. Force ignores suppression. |
| REF-13 | **1st of next month UTC**: take the UTC calendar month containing the date and add one month. 31 Oct 20:00 in New York is already 1 Nov UTC → 1 Dec. 31 Dec 23:30 UTC → 1 Jan of next year. |
| REF-14 | **After each refresh**, hand freed memory back to the OS. The heavy fallback replies can be megabytes. `malloc_zone_pressure_relief`. |
| REF-15 | **Single refresh** (Save, or a subscription switched on): the same prepare and apply as refreshAll, for one provider (max age 60 s unless forced). |

### Startup, edits and removal

| ID | Rule |
|----|------|
| REF-16 | **Hydrate at launch** from the readings cache: a cached reading whose binding is exhausted gets the reset fallback (REF-17) and suppression counted from the **reading's `fetchedAt`**, not from this launch, then `blocked`. Any other cached reading → `ready`. No cache → `idle`. The secret store is not read at launch. |
| REF-17 | **Reset fallback for saved readings**: constraints with a limit but no reset date get the 1st of next month UTC after `fetchedAt`, marked as estimates. |
| REF-18 | `invalidateKey(id)` (key changed): drop the in-memory key and bump the generation. |
| REF-19 | `resetReadings(id)` (server address changed): bump the generation, set `idle`, clear suppression, drop the in-memory key, delete the cached reading. Old-server numbers must not be shown. |
| REF-20 | `seed(reading, id)` (Save right after a successful test): bump the generation, cache the reading, then blocked or ready, as for a success. |
| REF-21 | `remove(id)`: bump the generation and drop state, suppression and the in-memory key. |
| REF-22 | `needsKeychainAccess` = any row in `failed(keychainUnavailable)`. Drives the banner (UI-5). |
| REF-23 | The "Updated" time = `lastRefreshed`, or before the first refresh, the newest cached reading's `fetchedAt`. |

---

## 5. Gateway calls (NET)

Source: `LiteLLMAdapter.swift`.

### Transport

| ID | Rule |
|----|------|
| NET-1 | `GET`, `Accept: application/json`, `Authorization: Bearer <key>` (the **only** place the key is revealed), timeout **8 s**. **Redirects are never followed**, here and in NET-17 and BAL: a request reaches only the address it was made for. Strip one trailing `/v1` from the base URL before appending the path; add query items when given, percent-encoded, with `+` sent as `%2B` (servers read a bare `+` as a space). |
| NET-2 | HTTP client: no response cache, no cookie store, always reload. ephemeral `URLSession`. |
| NET-3 | Response mapping, in order: **2xx** → JSON object (for `/user/info` and `/team/info`, decode only the needed fields first: PAR-14; if that fails, full parse; not a JSON object → `decoding("Response wasn't JSON.")`). **4xx/5xx whose body is a budget refusal** (PAR-11) → `budgetExceeded`. This check comes first, so a 401 "ExceededTokenBudget" counts as a budget refusal and a 429 budget refusal is not a rate limit. **3xx** → redirected. **401** → unauthorized. **403** → forbidden. **429** → rateLimited. **Other** → `server(status, first 400 bytes, sanitized; the key that was sent is removed first, whatever its format)`. Transport failure → `network(description)`. |
| NET-4 | Every response is offered to the debug dump (DBG-1). |

### Full check (no remembered owner)

| ID | Rule |
|----|------|
| NET-5 | `GET /key/info` → key constraints (PAR-2). Read `info.user_id` and `info.team_id` (empty string = none). |
| NET-6 | **Layers present (PAR-17)** → no further call: the gateway listed every budget that applies. |
| NET-7 | **Team budgets**: memo keys `membersme@{host}` (whole gateway) and `membersme@{host}:{userID or "self"}`. If either is set → heavy team path (NET-13). Else `GET /team/{team_id URL-path-encoded}/members/me` → PAR-6. If PAR-6 says "missing" (nil) → heavy path. **Unsupported error** (NET-11) → set the gateway memo if the endpoint is missing (NET-12), else the user memo → heavy path. **Any other error** (including a budget refusal here) → no constraints, partial with the team note. The shared team pool is deliberately not read: when it runs out, the gateway refuses `/key/info` with `Team=`. |
| NET-8 | **Account budget**: memo keys `v2user@{host}` and `v2user@{host}:{userID or "self"}`. If either is set → heavy user path (NET-14). Else `GET /v2/user/info` (with `?user_id=` when known) → PAR-7. Nil (someone else's record) → heavy path. Unsupported → memo as in NET-7 → heavy path. Other error → partial with the user note. |
| NET-9 | Result: key constraints + scope constraints, currency "USD", fetched now, `viewIsPartial` = a note was produced, `partialReason` = that note, owner = (userID, teamID, now). |

### Light path (owner remembered)

| ID | Rule |
|----|------|
| NET-10 | Team key: if either `membersme` memo is set → full check. Else `GET /team/{id}/members/me` → PAR-6. Personal key: if either `v2user` memo is set → full check. Else `GET /v2/user/info` → PAR-7. **Nil or empty** (no account-level budget, so the key's own cap matters and only `/key/info` has it) → full check. **Unsupported error** → full check (e.g. the key moved team, or was deleted: the full check says which). **Other errors propagate**: a budget refusal → blocked, network → failed. The light path sets no memos. Result: those constraints, "USD", now, **the remembered owner unchanged**, not partial. The key's cap is not in a light reading; that is why key-level rows always do the full check. |

### Fallback rules

| ID | Rule |
|----|------|
| NET-11 | **Unsupported** = unauthorized, forbidden, or server error 404/405. |
| NET-12 | **Endpoint missing** (the whole gateway lacks it) = 405, or 404 whose body, with spaces removed, is exactly `{"detail":"NotFound"}` or empty. Any other 404 ("not a member") affects only that user's keys. |
| NET-13 | **Heavy team path**: no team → nothing. If userID is known and memo `user@{host}:{userID}` isn't set: `GET /user/info?user_id=` (lean), errors ignored → PAR-5; if that answers, done. Then if memo `team@{host}:{team}` is set → partial (team note). Else `GET /team/info?team_id=` (lean) → team constraint (PAR-3) + member constraint (PAR-4) when userID is known. 401/403 → set memo `team@{host}:{team}` (normal for non-admin keys; stop paying for the call) → partial. Other error → partial. |
| NET-14 | **Heavy user path**: memo `user@{host}:{userID or "self"}` set → partial (user note). Attempts: `?user_id={userID}` (if known), then no query. For each, `GET /user/info` (lean) → PAR-8; a result → done. 401/403 → remember "refused", try the next. **Endpoint missing (NET-12) with no userID and nothing refused** → set memo `userinfo@{host}` and return nothing: a key with no user on a gateway that only offers `/key/info` has no account budget to miss. With that memo set and no userID → nothing, no call. Other error → partial at once. After all attempts: if refused, set the memo. Return nothing when there is no userID and nothing was refused (e.g. an admin service key has no account budget to miss); otherwise partial (user note). |
| NET-15 | Memos are per gateway (what one refuses says nothing about another) and **per process**: permissions change, and a relaunch re-checks everything. |
| NET-16 | Notes. User: "KeySpend can't see your account budget with this key, so this may show the key's budget only." Team: "KeySpend can't see your team's limits with this key, so a lower team limit may still apply." |

### Keyless server check

| ID | Rule |
|----|------|
| NET-17 | Before a typed key is ever sent, the editor checks the address is a LiteLLM gateway **without the key**: strip `/v1`, `GET {root}/health/liveliness`, timeout **6 s**, no cache, no Authorization header. Confirmed if the status is 200 and the first 200 bytes contain "alive" (case-insensitive). **Otherwise** `GET {root}/health`, same settings: confirmed if the status is 200 and the body is a JSON object whose `status` is the string "ok" (any case). (Gateways behind an extra auth layer lack the liveliness route but answer `/health` without a key; standard LiteLLM requires a key for `/health`.) |

---

## 6. Parsing (PAR)

Source: `LiteLLMAdapter.swift`, `LeanPayloads.swift`, `ISODate.swift`.

| ID | Rule |
|----|------|
| PAR-1 | **Numbers**: a JSON number, or a string that parses as a number (older builds send strings). Anything else = none. "NaN" and infinite values are no number. |
| PAR-2 | **/key/info**: needs an `info` object, else nothing. If PAR-17 finds budget layers, they **replace** everything below (the top-level numbers are then the binding layer's, not the key's). spent = `spend` (default 0), limit = `max_budget`. Requires `max_budget` to be a number **or** the `budget_duration` key to be **present** (see PAR-15), else nothing. Scope key, reset `budget_reset_at`, period `budget_duration`. No `budget_reset_at` → PAR-18 on `budget_period_start` (marked estimated). |
| PAR-3 | **Team budget** (`/team/info` or a team in `/user/info`): use `team_info` if present, else the object itself. Requires a numeric `max_budget`. spent = `spend` or 0. Scope team. |
| PAR-4 | **Member budget from /team/info**: memberships = `team_memberships` at top level or inside `team_info`. Take the one whose `user_id` matches, else nothing. Budget = its `litellm_budget_table`, else `team_info.team_member_budget_table` (team default), else the membership itself. Requires a numeric `max_budget`. spent = the **membership's** `spend` or 0. Scope teamMember. |
| PAR-5 | **Team and member budgets from /user/info `teams`**: team not listed → **nil** (fall back). Team constraint as PAR-3. "Mine" = the membership with a matching `user_id`, or the only membership if there is exactly one. If mine has a `litellm_budget_table` with a numeric `max_budget` → member constraint; if it has no table but a non-empty `budget_id` → **nil** (a budget exists but its numbers aren't here). |
| PAR-6 | **/team/{id}/members/me**: a `litellm_budget_table` object → numeric `max_budget` ? [member constraint (spent = top-level `spend`)] : []. No table but a non-empty `budget_id` → nil. Otherwise [] (no member budget). |
| PAR-7 | **/v2/user/info**: if a userID is expected and the reported `user_id` differs → nil. Requires `max_budget` numeric or `budget_duration` present (PAR-15) → [user constraint], else []. |
| PAR-8 | **/user/info** (heavy): no `user_info` object → [] if the payload has `user_id` (known user, no record yet), else nil. Reported ID = `user_info.user_id`, else the top-level `user_id`; if one is expected and differs → nil. spent = `user_info.spend`, else the sum of `keys[].spend`, else 0. Requires `max_budget` numeric or `budget_duration` present → [user constraint], else []. |
| PAR-9 | **Every constraint's** reset = `budget_reset_at` (PAR-13), period = `budget_duration`. |
| PAR-10 | Who's who: a record about another user is **never** shown as yours (PAR-7, PAR-8). |
| PAR-11 | **Budget refusal**: the body is a JSON object; error = its `error` object, else the root. type = `error.type` lowercased; message = `error.message`, else root `detail`, else "". It's a refusal if type is `budget_exceeded`, or the message contains (any case) "budget has been exceeded", "exceededtokenbudget" or "crossed spend within team". Scope = PAR-12. Spent = the number after "current cost:" or "current spend for token:". Limit = the number after "max budget:" or "max budget for token:". |
| PAR-12 | **Scope from message** (lowercased, in this order): contains "teammember=" or "within team" → teamMember; "team=" → team; "user=" → user; "token" or "key=" → key; else unknown. "TeamMember=" must be tested before "Team=". |
| PAR-13 | **Number after a label**: find the label (any case), skip whitespace, take the leading run of `0-9 . e E + -`, strip a trailing `,` or `;`, then parse. So "50.0," and "3.5e-06;" work. |
| PAR-14 | **Lean decoding** of `/user/info` and `/team/info` reads only the fields above (these replies embed every key in the team, megabytes on large teams). Numbers may be strings. The result must equal a full parse; on failure, fall back to the full parse. |
| PAR-15 | A `budget_duration` counts as present only when it is text: an explicit `null` is the same as a missing field. |
| PAR-16 | **Timestamps**, tried in order: ISO 8601 with fractional seconds; ISO 8601 without; `yyyy-MM-dd'T'HH:mm:ss.SSSSSSXXXXX` (six-digit fraction and offset); the same with a literal `Z`; then **no time zone**: `yyyy-MM-dd'T'HH:mm:ss`, with `.SSSSSS`, with `.SSS`, all read as **UTC**. Empty or unparseable → none (never fail a whole response over a date). |
| PAR-17 | **Budget layers** (some gateways send `info.metadata.<name>.layers`, an array with `budget_usd` entries): one constraint per layer with a numeric `budget_usd` (PAR-1; null = no limit, skipped). Scope from `scope` (any case): `key` → key; `personal`/`user` → user; `tenant`/`team` → team; else unknown. spent = `spent_usd` or 0. Reset = PAR-18 on `period_start`, marked estimated. Other fields beside them (`limited_by`, `remaining_usd`, `key_spent_usd`, `kind`, names and ids) are not read. |
| PAR-18 | **Estimated reset from a period start**: only when the start (PAR-16) is the 1st of a month at 00:00:00 UTC → the 1st of the next month, 00:00 UTC; nil for any other start, or when that date is not in the future. The gateway reports no period length, so this assumes LiteLLM's monthly budgets. |

---

## 7. Secret storage (KEY)

Source: `KeychainStore.swift`, `UsageCoordinator.swift`, `Settings.swift`.

| ID | Rule |
|----|------|
| KEY-1 | **One item holds every key**: a JSON map `{providerUUID: key}`. One launch = at most one OS prompt, however many APIs. Keyed by UUID, never name. |
| KEY-2 | Item identity: service `io.github.vardhanak.KeySpend`, account `bundle.v1`, in the login keychain (a file on this Mac). `kSecAttrSynchronizable` is false on every call: never in iCloud Keychain. |
| KEY-3 | The decoded map is cached in memory after the first read. All access is serialised by a lock. |
| KEY-4 | **Load(id)**: the map's entry; a malformed item → error. |
| KEY-5 | **Refusal memory**: when the user refuses access (auth failed or cancelled), further loads fail at once for **60 s** instead of each raising a prompt. Cleared by refreshAll(force), the banner's Allow, and Save. |
| KEY-6 | **Locked** (store temporarily unavailable, e.g. just after wake) is distinct from refused: retried on the next refresh. |
| KEY-7 | **Save(key, id)**: clear the refusal memory, load the map, set the entry, write. Created items ask for `WhenUnlockedThisDeviceOnly`; the login keychain doesn't record it and is unlocked from login on. |
| KEY-8 | **Delete(id)**: remove the entry and rewrite if it existed. Done in the background when a provider is removed. Remembered in UserDefaults `keyRemovals.v1` until it succeeds and tried again at launch, so a refused or locked Keychain never leaves a removed key behind. |
| KEY-9 | **Duplicate check** `owner(of: key, among: ids)`: compare inside the store layer (secrets never leave it); trim the pasted key; empty → none; only the given (current) providers count. If there are no providers, **don't touch the store at all** (a read on a new build could prompt for nothing). |
| KEY-10 | The coordinator keeps an in-memory key per provider (REF-8), so opening the panel never re-reads the store. |

---

## 8. Non-secret storage (STO)

Source: `Settings.swift`.

| ID | Rule |
|----|------|
| STO-1 | **Providers file** `providers.json` in the app's data folder, written **synchronously and atomically** on every change, so quitting right after an edit can't lose it. |
| STO-2 | **Load order**: the file decodes → use it and **don't rewrite it**. The file exists but won't decode → copy it aside as `providers.unreadable-<unix seconds>.json` (never overwrite in place), then fall back. Fallback: the preferences mirror (STO-3), else an empty list; then write the file. |
| STO-3 | providers are also mirrored to UserDefaults `providers.v1` (migration/fallback source). |
| STO-4 | **Readings cache**: a map `{providerUUID: reading}`, read-modify-written on every change. UserDefaults `lastReadings.v1`. |
| STO-5 | **Remove provider**: drop it from the list, delete its secret in the background (KEY-8), drop its cached reading, persist. |
| STO-6 | Data folder. `~/Library/Application Support/KeySpend/`. |

---

## 9. App shell (APP)

Source: `KeySpendApp.swift`, `AppModel.swift`, `MenuBarLabel.swift`, `WakeObserver.swift`.

| ID | Rule |
|----|------|
| APP-1 | Lives only in the menu bar: no Dock icon, no app-switcher entry, no background daemon. |
| APP-2 | The icon is the **same in every state** (recognisable in a crowded bar): half full; budgets and problems show inside the panel. App icon: the same shape in orange (`packaging/AppIcon.icon`). |
| APP-3 | Clicking the icon opens one panel, **340 pt wide**, containing everything: usage, Settings and the editor are routes inside it, not separate windows (a separate window is easy to lose without a Dock icon). |
| APP-4 | **Starts at login**, always; there is no setting. Never overrides a user who disabled it in the OS. `SMAppService.mainApp.register()`. |
| APP-5 | At launch: load settings, hydrate from cache (REF-16), refresh (REF-1a), check for updates once (UPD-2), start the wake/unlock observers. |
| APP-6 | Quit is in the panel footer (and on the first-run screen). |
| APP-7 | The panel stays fully on screen and keeps its place when its height changes (switching routes, an error line appearing). `MenuBarExtra` places and sizes it. |

---

## 10. Screens (UI)

Source: `PanelView.swift`, `ProviderRow.swift`, `SettingsViews.swift`, `GeneralSettings.swift`.

### Navigation

| ID | Rule |
|----|------|
| UI-1 | Routes: **usage**, **Settings** (API list), **editor** (new or existing). The editor remembers where it was opened from (usage or Settings) and Back returns there. |
| UI-2 | **First run** (no providers, on the usage route): show the editor for a new key in first-run mode (EDT-1). |
| UI-3 | **Panel closes**: if not on the editor, return to usage for the next open. On the editor, stay (the user may have left to copy an address or key); the draft survives (EDT-3). |

### Usage screen

| ID | Rule |
|----|------|
| UI-4 | Header: the app icon + "KeySpend"; **+** (tooltip "Add key", disabled at 10); **refresh** (spins while refreshing, disabled while refreshing; tooltip "Refresh all"; force). |
| UI-5 | **Secret-store banner**, once (not per row), when REF-22 is true: "KeySpend needs Keychain access to read your keys." + **Allow** → refreshAll(force). |
| UI-6 | **Update banner** when an update is available (UPD-4). |
| UI-7 | One row per provider (UI-9…UI-12). Clicking a row opens its editor. Rows highlight on hover. |
| UI-8 | Footer: **Settings**; "Updated {age}" (REF-23, FMT-5), re-rendered every **15 s** while open so "just now" doesn't linger; **Quit**. |

### Provider row

`shown` = the reading's BUD-2 for the provider's display level.

| ID | Rule |
|----|------|
| UI-9 | **Headline** (right side) by state: unconfigured → "No key" (secondary). idle, or refreshing with no reading → "Checking…". blocked → "Exhausted" (orange). failed(unauthorized) → "Key not valid" (red). failed(other) with a previous reading: if shown has a fraction → warning icon + ring + "N% left" at 60 % opacity; else if shown has a remaining → warning + amount; else just the warning icon. ready, or refreshing with a reading: shown has a fraction → ring + "**N% left**" (FMT-7); else a remaining → amount (FMT-1); else "No limit". A spinner sits beside the headline while refreshing. |
| UI-10 | **N% left** = round-half-away-from-zero((1 − fractionUsed) × 100), with left clamped to 0…1. |
| UI-11 | **Gauge bar** under the name (hidden for invalid keys): fraction used; orange when blocked, otherwise the colour scale. **Colour scale** for fraction *left*: < 0.2 red, < 0.5 orange, else green. The ring uses the same scale and draws at least 3 % of the circle. |
| UI-12 | **Detail line** (one line, truncated): unconfigured → "No key saved. Add one in Settings." failed(unauthorized) → "Deleted or expired. Replace or remove it." failed(other) → shortMessage. blocked with shown having a limit → "{label} · ${spent} of ${limit} used · {reason}" in orange, where reason = "{binding short label} reached" if the binding isn't the shown budget, else the short reset of (shown's reset or the state's reset, with shown's estimate flag; without either, FMT-6's named period); blocked otherwise → "Exhausted · {short reset of the state's reset}". Anything else with a reading whose shown has a limit → "{label} · ${spent} of ${limit} used · {short reset}". Amounts use FMT-3. |
| UI-13 | **Label** = shown's short label, plus " (no key limit set)" when the level is key but shown isn't a key budget, or " (no account budget)" when the level is account but shown is neither teamMember nor user. |

### Settings (API list)

| ID | Rule |
|----|------|
| UI-14 | Header "Settings" with Back → usage; "Add key" (disabled at 10). Empty: "No keys yet" / "Add your API key to see how much budget is left." |
| UI-15 | Each row: key icon, name, status, chevron; click → editor. Status: invalid key → "Key not valid" (red); failing (unauthorized or forbidden) → "Can't read usage" (orange); blocked → "Exhausted"; shown with a fraction → "N% left" (FMT-7); else "—". |
| UI-16 | A trash button appears **only on failing rows** (unauthorized or forbidden) → inline "Cancel" / "Remove" confirmation → remove (STO-5 + REF-21). |
| UI-18 | **Alerts section** between the key list and the footer: three thresholds, each a checkbox and an editable percentage, with the note "Notifies you when a key has used this much of the budget it shows on the home screen, or a subscription this much of a limit." A percentage is applied when its field is left or Return is pressed, not per keystroke. when notifications are denied, says so with a button to System Settings. |
| UI-17 | Footer: "Version {version}" and the update control (UPD-5). |

---

## 10a. Budget alerts (ALR)

Source: `Alerts.swift` (rules), `Notifier.swift`, `AlertsSection.swift`.

| ID | Rule |
|----|------|
| ALR-1 | **Three thresholds, one set for every key**: percent of the budget *used*, default 50, 90 and 100, all on. Each can be changed (clamped to 1…100) or switched off. |
| ALR-2 | **Which budget**: the one the key shows on the home screen (BUD-2 for its display level). A blocked key counts as 100 % of the budget that blocked it, whichever is shown, because the row says "Exhausted". No limit → no alert. |
| ALR-3 | Checked when a fresh result is applied (REF-9) or seeded (REF-20), never on cached readings, errors or running refreshes. |
| ALR-4 | **Once per crossing**: the highest threshold announced is remembered per key and budget, across relaunches. A jump past several thresholds sends one alert, for the highest. A key first seen above a threshold alerts once. |
| ALR-5 | **Starts over** when usage falls below the announced threshold (reset, or limit raised), or when the remembered reset date has passed and the gateway reports a different one. A budget not currently shown starts over once it has room again. Removing a key forgets its alerts. |
| ALR-6 | **Text**: title "{name}: {N}% used" (rounded down), or "{name}: budget exhausted" when blocked. Body "{short label} · ${spent} of ${limit} used · {short reset}", or "{short label} · {short reset}" without numbers. Never provider text. |
| ALR-7 | **15-minute check** while any threshold is on; stopped when all are off. a suspending clock, so it doesn't fire at wake before the network is back. |
| ALR-8 | `UserNotifications`; permission is asked at launch once a key exists, when a threshold is switched on, or at the first alert. A newer alert for a key replaces its older one. Stored in UserDefaults `alerts.v1` and `alertsSent.v1`. |

---

## 10b. Subscriptions (SUB)

Source: `Subscriptions.swift`, `LocalTool.swift`,
`SubscriptionViews.swift`.

| ID | Rule |
|----|------|
| SUB-1 | **Read through the user's own tool**, never through its sign-in: Claude by running `claude -p /usage` (no model call, no cost; user settings, hooks and MCP servers are not loaded), Codex by asking `codex app-server` for `account/rateLimits/read`. The tool is looked for in the usual install folders, gets a minimal environment, 30 s at most, and is always stopped afterwards. |
| SUB-2 | **Limits**: whatever the plan reports, one or two windows, each a percentage used and an optional reset time. Claude: "5-hour" and "Weekly" (all models); a weekly limit for a single model is ignored, since reaching it doesn't stop the others. Codex: named after the reported length (300 min "5-hour", 1,440 "Daily", 10,080 "Weekly"). |
| SUB-3 | **Never guess**: wording that isn't recognised is an error, not a number; an unreadable reset time is "not reported". REF-13's monthly estimate doesn't apply. |
| SUB-4 | **Errors**: tool not installed, not signed in with a subscription, or answer not understood. The tool's own text is never shown or logged. |
| SUB-5 | **Refresh**: with the keys, on the same events, but at most once a minute unless forced (Claude's service limits how often it can be asked). A limit that is reached waits for its reset time or 24 h (REF-12); without a reset time it isn't put on hold. No Keychain access. |
| SUB-6 | **Row**: the limit that runs out first sets "N% left" and the bar. Detail line: the 5-hour limit first, "5-hour {N}% used, resets {time} · Weekly {N}%"; without one, the limit that runs out first. A used-up limit goes first instead: "{name} limit reached, resets …" in orange. The reset is a time of day within 24 h, else a date. |
| SUB-7 | **Own screen**: every limit with its bar and reset, the update age, any error, and "Stop tracking". |
| SUB-8 | **Turned on** with a switch per plan in Settings, between the keys and Alerts, and under the first-run form. One entry per plan; doesn't count towards the 10 keys. |
| SUB-10 | **Several Claude accounts**: each `~/.claude-<name>` folder Claude Code has used gets its own switch, and its tool runs with that folder as `CLAUDE_CONFIG_DIR`. A second account is set up outside the app (`macos/README.md`); the app never signs in itself. The account email comes from `claude auth status`; it shows in Settings and on the plan's own screen, and in the row title and alerts once a plan has more than one entry. Codex doesn't report its account. |
| SUB-11 | **5-hour reset notice** (on by default, a checkbox in Alerts): when a 5-hour limit that has been used starts over, "Claude: 5-hour limit has reset". Handed to the system for the exact reset time after every fresh reading, replaced when that time changes, cancelled when switched off or the subscription is no longer tracked. Reaching the limit is announced separately (SUB-9, 100 %). |
| SUB-9 | **Alerts** use the same thresholds (ALR-1), for each limit separately: "Claude: Weekly limit 91% used", "Claude: 5-hour limit reached". |

---

## 10c. Prepaid services (BAL)

Source: `BalanceAdapters.swift`.

| ID | Rule |
|----|------|
| BAL-1 | OpenRouter, DeepSeek, Kimi (international platform) and Vercel AI Gateway are added like a key, with a **Provider** choice first; no server address or level choice. Addresses are fixed, so a key only goes to its own service. An empty name becomes the service's name. |
| BAL-2 | **Balance**: money left in the currency the service states, "$12.40 left" where a key with a limit shows "N% left"; detail "Balance · $12.50 used so far", or "Prepaid balance · no limit or reset date" when the used amount isn't reported. No reported balance is an error, never zero. DeepSeek with several currencies: the first with money in it. |
| BAL-3 | **OpenRouter** also reports the key's limit: used = limit − remaining (its `usage` is all-time), "Resets monthly" as stated, no date made up. The limit leads; the balance follows in the detail line. A key without access to credits still works. |
| BAL-4 | Error replies: only the status is used, never the text. REF-13's monthly estimate and the wait until a reset (REF-12) don't apply. |
| BAL-5 | **Low balance alert**: once when the balance falls below an amount (default 5, in the balance's own currency; 0.01…100,000; can be switched off), again only after it was topped up. Its field shows in Alerts once such a service is added. |

---

## 11. Editor (EDT)

Source: `SettingsViews.swift` (`ProviderEditor`, `UsageDetails`), `KeyField.swift`.

| ID | Rule |
|----|------|
| EDT-1 | Title: first run → "Welcome to KeySpend" with the app icon and **no Back**; new → "Add key"; existing → its name. Header right: while saving, a spinner + "Saving…"; else trash (existing only, tooltip "Remove key") and **Save**. |
| EDT-2 | Remove → confirmation row "Remove this key from KeySpend?" Cancel / Remove → remove the provider (STO-5, REF-21), clear the draft, go back to where the editor was opened from if providers remain, else usage. |
| EDT-3 | **Draft**: name, address, typed key and level are kept in memory on every change and restored when the editor reopens for the same target. Never written to disk (it may hold a key). Cleared on Save, Back and Remove. |
| EDT-4 | Fields. New only: a hint, "Paste an API key from your LiteLLM gateway." (a prepaid service: "… from your {service} account.") and the **Provider** choice. Then **Name** (placeholder "Work"); **Server address** (placeholder "https://gateway.example.com", **never pre-filled**); **Show on home screen**: segmented "Account" / "Key limit", default Account; **API key** (EDT-5); the check row (EDT-10); the error text. Footer: "Kept in this Mac's Keychain. Sent only to your server.", or "… Sent only to {service}." |
| EDT-5 | **Key field**: hidden by default (secure input), an eye button toggles Show, a copy button. The *active key* = the typed key (trimmed) if any, else the saved key, else none; Show and Copy are disabled without one. Placeholder: saved key masked (EDT-6), or in full while revealed; with no saved key, "Paste your API key" (new) or "No saved key. Paste one" (existing). |
| EDT-6 | **Mask**: trim; under 12 characters → "••••" (the mask would give most of it away; empty stays empty); otherwise prefix ("sk-" if it starts with that, else the first 3 characters) + "…" + the last 4. |
| EDT-7 | The saved key is read from the secret store (off the UI thread) only while an existing provider's editor is open, and dropped when it closes. Reveal is turned off when the panel closes and when the editor goes away. |
| EDT-8 | **Copy key**: put the key on the clipboard for this Mac only (`currentHostOnly`: not offered to the user's other Apple devices), marked as concealed (so clipboard-history apps skip it); after **60 s**, or when the app quits, clear it **only if nothing was copied since**; the clearing survives the panel closing; the button shows a checkmark for 1.5 s. pasteboard type `org.nspasteboard.ConcealedType`, compared by `changeCount`. |
| EDT-9 | *(Removed: no level note. The home row's suffix, UI-13, says when the chosen budget isn't reported.)* |
| EDT-10 | **Automatic check**: runs about **1 s** after the last change to the address or key, once both are filled. Any change cancels a pending or running check (a late result is ignored). Steps: show "Checking your budget…"; duplicate check (EDT-11); an API key in the address → EDT-16's error; the address fails validation → show its error; keyless gateway check (NET-17) fails → "Couldn't confirm a LiteLLM server at this address. Check it, or click Save to try anyway." (some gateways hide their health check, so this doesn't block Save); then the test (EDT-12). |
| EDT-11 | **Duplicate messages**: the same key this entry already has → "This is already the saved key. Paste a new key to replace it."; a key saved under another entry → "This key is already added as “{name}”." |
| EDT-12 | **Test**: a full check (no remembered owner) with the typed key. Remember (inputs, reading). Results: the binding is exhausted with a limit → orange "Key works, but its budget is exhausted · ${spent} of ${limit}"; shown has a limit → green "Connected · {short label} · ${spent} of ${limit} used, N% left"; else a balance → green "Connected · {balance} left", or at zero or below orange "Key works, but its balance is used up · {balance} left"; else green "Connected · no budget limit set". Errors: budget refusal → orange "Key works, but its budget is exhausted"; other provider error → red shortMessage; anything else → "Couldn't reach the server." |
| EDT-13 | **Level switch** on an existing provider applies **at once** (no Save needed; leaving can't drop it). No refresh is needed (REF-11). |
| EDT-14 | **Save**: a name is required ("Give this key a name."); a new entry requires a key ("Paste your API key."); no key in the name or address (EDT-16); the address must validate (its error message). Then, showing "Saving…": for a gateway whose address is new or changed, and not just tested or already reported as unconfirmed, the keyless check (NET-17); not confirmed → "Couldn't confirm a LiteLLM server at this address. Check it, or click Save again to use it anyway.", nothing saved or sent. Then if a key was typed → duplicate check (shown on the check row, Save stops) → save to the secret store off the UI thread (failure → "The key couldn't be saved to your Keychain.") → invalidateKey (REF-18). If an existing entry's server changed (compared after trimming, lowercasing, stripping trailing slashes and one `/v1`) → resetReadings (REF-19). Add or update the provider; clear the draft; go to usage **only if the user is still on this editor**. Then, if the last test used the same inputs and is under **120 s** old → seed (REF-20); otherwise refresh(force). Saving an existing entry with the key field blank keeps the saved key. |
| EDT-15 | **Usage details** (top of an existing provider's editor). With a reading: the shown budget's long label, an "On home screen" badge, "${spent} of ${limit}" (or "${spent} used · no limit"); each other limit (BUD-4) as "{long label}  ${spent} of ${limit} (${remaining} left)"; the long reset description (FMT-6) of the shown budget; "Updated {age}" (re-rendered every 15 s); the partial note with an icon if partial. Without one: "No usage read yet." Then: failed → full error message; blocked → if BUD-5 applies, "This key's own limit (${key cap}) is used up, so requests with this key are refused. Raise it on your gateway, or use another key." else "{scope long label} is exhausted. AI requests will fail until it resets or is raised." |
| EDT-16 | **A key in the wrong field**: a name or address that contains the entry's key, or anything like `sk-…` or `vck_…` with 16 or more characters, is refused: "There's an API key in the name or address. Put it only in the API key field." Both are saved in a plain file. |

---

## 12. Updates and app info (UPD, CFG)

Source: `UpdateCheck.swift`, `AppModel.swift`, `AppInfo.swift`, `GeneralSettings.swift`, `PanelView.swift`.

| ID | Rule |
|----|------|
| UPD-1 | The feed is a small JSON file: `{"version": "0.2.0", "url": "…zip", "notes": "…"}` (url and notes optional; a url that isn't https is ignored). No feed URL baked in → update checks are **off** and no update UI shows. |
| UPD-2 | Checked **once at launch** and when the user asks in Settings. Never on a timer. Never downloads or installs anything. One check at a time. |
| UPD-3 | Fetch: timeout **10 s**, no cache, status 200 only, decode the JSON; any failure → "failed", never shown as an error on the main screen. **isNewer**: trim, strip leading `v`/`V`, split on ".", each part's leading digits as an integer (otherwise 0), compare numerically, padding missing parts with 0. So "0.10.0" > "0.9.2" and "1.2" = "1.2.0". |
| UPD-4 | Banner: "Version {v} available" + a button "Copy update command" (copies the platform's update command, then says "Copied"; tooltip = the command) + a "Download" link when the feed has a url. The command: `brew update && brew upgrade --cask keyspend`. |
| UPD-5 | Settings footer control: no feed → nothing; checking → spinner; update with url → "Download {v}" link; else a button labelled with the last result ("Up to date" / "Couldn't check. Try again") or "Check for updates". A failed check keeps any update already found. |
| CFG-1 | The update feed address is set at build time from the environment variable `UPDATE_FEED_URL`; trimmed, empty = absent. Info.plist key `KeySpendUpdateFeedURL`. |
| CFG-3 | Version shown = the app's marketing version (`CFBundleShortVersionString`). |

---

## 13. Privacy, formatting, debug (PRV, FMT, DBG)

Sources: `Redaction.swift`, `Formatting.swift`, `DebugDump.swift`.

| ID | Rule |
|----|------|
| PRV-1 | **Redacted** wraps every API key: printing, interpolating, logging or `dump()`ing it gives `<redacted>`; only an explicit `reveal()` returns it, used where the Authorization header is built and in the key field. |
| PRV-2 | **Sanitizer**, replacements in order: emails `[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}` → `<redacted>`; key-shaped `sk-…` and `vck_…` (3 or more characters after the prefix) → `sk-<redacted>`, `vck_<redacted>`; signed tokens `eyJ…` → `<redacted>`; the value after "Bearer" when it has a digit → `<redacted>`; long hex `\b[A-Fa-f0-9]{24,}\b` → `<redacted>`. Where the key that was sent is at hand (error bodies, DBG-1), that exact key is removed first. Applied to server error bodies and to the server, network and decoding messages. |
| PRV-3 | HTTPS only (DM-4). The key goes only in the Authorization header, and only after the keyless check (NET-17) in the editor. It never follows a redirect (NET-1). |
| FMT-1 | **Amount**: with a currency code, the locale's currency style (one formatter per currency); without one, a decimal with exactly 2 fraction digits. Locale-aware. |
| FMT-2 | **Compact** (culture-invariant): \|v\| ≥ 1000 → one decimal + "k" ("1.2k"); whole numbers → no decimals ("100"); otherwise 2 decimals ("41.25", "52.40"). |
| FMT-3 | **Dollars**: "$" + compact; negative → "-$" + compact(−v). |
| FMT-4 | Rounding: "N% left" rounds half away from zero (UI-10). |
| FMT-7 | **Amount left** (headline, key list, Test result): "N% left" (N = 100 × (1 − fraction used), clamped to 0…1, rounded as UI-10). When N is 0 and remaining ≥ $0.005: the percentage with one decimal ("0.4% left"); if that reads 0.0, two decimals ("0.04% left"); if that reads 0.00, "<0.01% left". So a key with money left never reads 0%. |
| FMT-5 | **Age**: < 10 s "just now", < 60 s "{s}s ago", < 1 h "{m}m ago", < 1 d "{h}h ago", else "{d}d ago" (whole units, truncated; negative = 0). |
| FMT-6 | **Reset, long**: none → "Reset date not reported"; else "Resets {medium date, short time}", or "Resets around {…} (estimated)". **Short**: none → "Resets daily/weekly/monthly" when the service names only the period, else "Reset date not reported"; else "Resets {day + short month, localised}", or "Resets ~{…}". Locale-aware. |
| DBG-1 | **Debug dump**, opt-in: on only while the folder `<data folder>/debug` exists. Each gateway response is written as `{unix ms}-{path with / → _}.json`: path, status, headers (only those containing "ratelimit", and `retry-after`), elapsed ms, byte count, and the body **scrubbed**: dictionary keys containing key/token/secret/password/email/metadata (except those ending in `_limit`, and exactly `keys`) → `<redacted>`; strings containing "@" → `<redacted>`, other strings and the first 400 bytes of a non-JSON body → sanitizer (PRV-2). The Authorization header is never written. |

---

## 14. Concurrency (CON)

| ID | Rule |
|----|------|
| CON-1 | UI state is changed only on the UI thread. Network work runs concurrently per provider. Secret-store reads run on one serial background queue. |
| CON-2 | A **generation counter** per provider is bumped on key change, server change, seed and removal. Results from an older generation are discarded. |
| CON-3 | An **in-flight set** stops a Save refresh and a background refresh from fetching the same key twice. |
| CON-4 | The editor's test runs are identified; a superseded test's result is ignored. |

---

## 15. Packaging and distribution (PKG)

| ID | Rule |
|----|------|
| PKG-1 | SwiftPM build assembled into `KeySpend.app` (`macos/packaging/build-app.sh`). Bundle id `io.github.vardhanak.KeySpend`, `LSUIElement`, minimum macOS 26, hardened runtime with every signature, debug symbols stripped (they hold the builder's user name and paths), **no sandbox** (it would stop SUB-1 from running the user's tools). Signing identity picked in order: Developer ID Application, Apple Development, self-signed "KeySpend", ad-hoc. Only Team-ID certificates stop Keychain prompts after updates. |
| PKG-2 | Release (`release.sh`): the version may not be lower than the current one; bumps version and build number; builds for Apple silicon and Intel; signs, and notarizes when a profile is given; stops if the signing certificate's name contains an email address (unless `ALLOW_EMAIL_IN_SIGNATURE=1`) or the app contains the home folder's path; zips; writes `Casks/keyspend.rb` (with SHA-256) and `latest.json` in this repository. Upload the zip **before** pushing those two. |
| PKG-3 | The cask never removes macOS's download check; when a release isn't notarized, it says how to allow the first opening. `zap` removes the data folder and preferences; a caveat says uninstalling leaves the Keychain item. |

---

## 16. Known gaps

1. **A budget refusal from `members/me` during a full check becomes "partial",
   not "exhausted"** (NET-7). It can only happen when `/key/info` succeeded just
   before, so it is probably harmless.
