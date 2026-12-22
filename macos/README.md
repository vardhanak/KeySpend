# KeySpend: how it works and how to build it

To install and use the app, see the [main README](../README.md). Every rule it
follows is in [docs/SPEC.md](../docs/SPEC.md).

## What the numbers mean

A key can report one budget while a **different, tighter** budget is the one
that actually refuses your calls. A real example: the key says `max_budget: 100`
with nothing spent, but requests fail against a team-member budget of 50.

KeySpend handles this by tracking every limit it can see as a separate
*constraint*, each with a scope — key, user, team, or your share of the team
budget. The row shows the **tightest** one and names its scope. If the app can
only see some of them, it says so rather than implying the picture is complete.

Other things it refuses to fake:

| Situation | What KeySpend shows |
|---|---|
| No limit reported | "No limit" — not "0 left" |
| Budget used up | "Exhausted", and stops calling until it lifts |
| Reset time not reported | "Reset date not reported" |
| Exhausted, reset time not reported | LiteLLM's monthly reset (1st, 00:00 UTC), marked as a guess: "Resets ~1 Nov" |
| Refresh failed | Last known value, with its age and the error |

When a budget is used up, KeySpend stops checking that key until its reset
date or 24 hours after the last check, whichever comes first. A monthly reset
shows up straight away, and an admin raising the limit mid-month shows up
within a day. The refresh button checks it immediately.

## What it reads on your Mac

The app is not sandboxed, because macOS would otherwise stop it from running
the tools below. This is everything it touches:

- its own folder, `~/Library/Application Support/KeySpend`, and its own
  preferences and Keychain item;
- for Claude, the output of `claude -p /usage`, which makes no model call, and of
  `claude auth status` for the account's email; also the names of `~/.claude-*`
  folders, to find other accounts;
- for Codex, the rate limits reported by `codex app-server`.

To track another Claude account, sign in to it once in Terminal. It then gets its
own switch in Settings:

```bash
CLAUDE_CONFIG_DIR="$HOME/.claude-2" claude auth login
```

It never reads your Claude or Codex sign-in. Those tools contact their own
services when asked.

## Privacy

Error messages from gateways are not written with your privacy in mind —
LiteLLM's budget errors embed the email address of whoever owns the budget.
Everything shown or logged passes through a sanitizer that strips emails, API
keys, and long hashes first. API keys are wrapped in a type that cannot be
printed or interpolated; only an explicit `.reveal()` at the point of a request
returns the string.

## Development

Needs macOS 26 and the full Xcode: SwiftUI's `@State` and `@Observable` are
macros whose plugins don't ship with the Command Line Tools. Any editor works.
Run these from this folder:

```bash
swift build
```

```bash
swift run keyspend-selftest
```

```bash
./packaging/build-app.sh
```

The last one builds and signs the app, and **replaces** `KeySpend.app` in the
`Applications` folder of your home folder. To build it somewhere else, set
`KEYSPEND_APP` to a path.

| Folder | What is in it |
|---|---|
| `Sources/KeySpendKit` | Reading services, budget rules, alerts, Keychain, refresh policy |
| `Sources/KeySpend` | The SwiftUI menu bar app |
| `Sources/KeySpendTests` | The self-test, a plain program with fake servers |
| `packaging` | Icon, Info.plist, build and release scripts ([how to release](packaging/README.md)) |

To see what a gateway really answers, create the folder
`~/Library/Application Support/KeySpend/debug`. Cleaned copies of each reply are
saved there until you delete it. Check them before sharing.
