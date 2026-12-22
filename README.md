<p align="center"><img src="docs/images/icon.png" width="112" alt=""></p>
<h1 align="center">KeySpend</h1>
<p align="center">See how much AI budget you have left, from the Mac menu bar.</p>

<p align="center">
  <img src="docs/images/panel-dark.png" width="340" alt="The KeySpend panel, listing what is left on three subscriptions and six API keys">
</p>

KeySpend shows your AI subscription limits, API key budgets and prepaid
balances in one small panel, and tells you before you run out.

**[What it does](#what-it-does)** ·
**[What it can read](#what-it-can-read)** ·
**[Screenshots](#screenshots)** ·
**[Install](#install)** ·
**[How to use it](#how-to-use-it)** ·
**[Privacy](#privacy)**

## What it does

**See what is left**

- One row for each key and subscription: "59% left" or "$12.40 left", a coloured
  bar, how much is used, and when it resets.
- For a LiteLLM key, choose what the row shows: your **account** budget or the
  **key's own limit**. If another limit stops the key first, the row names it.
- Click a row for the details: every limit that applies, the exact reset time and
  when it was last updated.
- Without a connection you still see the last known number, with a warning sign.

**Get told in time**

- A notification at 50%, 90% and 100% used, when a prepaid balance runs low, and
  when a 5-hour subscription limit has reset. You choose the numbers.

**Manage your keys**

- Up to 10 API keys, plus your Claude and Codex subscriptions, including several
  Claude accounts.
- Paste a key and it is checked by itself, before you save it. A key you already
  added is pointed out.
- Show, copy, replace or remove a saved key. A copied key is cleared from the
  clipboard after 60 seconds.
- Clear messages when something is wrong: key not valid, server not reachable,
  budget used up.

**Stay out of the way**

- It lives only in the menu bar, starts at login, and tells you when there is a
  newer version. It never sends prompts and never changes your keys or budgets.

## What it can read

| Source | What you see | What you need |
|---|---|---|
| Claude subscription | 5-hour and weekly limits, for one or more accounts | [Claude Code](https://code.claude.com), signed in |
| Codex (ChatGPT subscription) | The limits your plan reports | Codex, signed in |
| LiteLLM gateway | Your account, team or key budget | The gateway's address and an API key |
| OpenRouter | Key limit and credit balance | An API key |
| DeepSeek, Kimi, Vercel AI Gateway | Prepaid balance | An API key |

"OpenAI-compatible" alone isn't enough for a gateway: that describes how you send
prompts, and has no standard way to ask for a budget. KeySpend uses LiteLLM's own
budget calls.

The balance services were built from their published API documentation and
haven't been tried with real accounts yet. If one shows something wrong, please
[open an issue](https://github.com/vardhanak/KeySpend/issues).

## Screenshots

The names, keys and numbers in these pictures are made up.

<table>
<tr>
<td valign="top" align="center"><b>When something needs attention</b><br><br><img src="docs/images/warnings-dark.png" width="300" alt="Rows for a used-up limit, a key that is no longer valid and a server that can't be reached"></td>
<td valign="top" align="center"><b>Settings: keys, subscriptions and alerts</b><br><br><img src="docs/images/settings-dark.png" width="300" alt="Settings with six API keys, three subscriptions and the alert choices"></td>
</tr>
<tr>
<td valign="top" align="center"><b>Add a gateway key</b><br><br><img src="docs/images/add-gateway-dark.png" width="300" alt="The Add key page for a LiteLLM gateway, connected"></td>
<td valign="top" align="center"><b>Add a key from another service</b><br><br><img src="docs/images/add-service-dark.png" width="300" alt="The Add key page for OpenRouter, connected"></td>
</tr>
<tr>
<td valign="top" align="center"><b>Edit a key</b><br><br><img src="docs/images/edit-key-dark.png" width="300" alt="The edit page of a key, with its account budget and key limit"></td>
<td valign="top" align="center"><b>A subscription's limits</b><br><br><img src="docs/images/subscription-dark.png" width="300" alt="A Claude subscription with its 5-hour and weekly limits"></td>
</tr>
<tr>
<td valign="top" align="center"><b>First start</b><br><br><img src="docs/images/welcome-dark.png" width="300" alt="The welcome page, asking for a key or a subscription"></td>
</tr>
</table>

## Install

Needs macOS 26 or later, on Apple silicon or Intel.

### Homebrew

```bash
brew tap vardhanak/keyspend https://github.com/vardhanak/KeySpend
```

```bash
brew install --cask vardhanak/keyspend/keyspend
```

**The first time you open it**, macOS says it can't check the app, because it
isn't notarized by Apple yet. Open **System Settings → Privacy & Security** and
click **Open Anyway**. If you'd rather not, build it yourself.

You can also download the app from the
[releases page](https://github.com/vardhanak/KeySpend/releases) and move it to
your Applications folder.

To update later:

```bash
brew update && brew upgrade --cask keyspend
```

After an update, macOS may ask again whether to open KeySpend and whether it may
read its keys. Choose **Open Anyway** and **Always Allow**.

To remove it:

```bash
brew uninstall --cask keyspend
```

### Build it yourself

Needs the full Xcode, not only the Command Line Tools.

```bash
git clone https://github.com/vardhanak/KeySpend.git
```

```bash
cd KeySpend/macos && ./packaging/build-app.sh
```

This puts `KeySpend.app` in the `Applications` folder of your home folder.

## How to use it

1. Open KeySpend. Its icon appears in the menu bar; click it.
2. **Add an API key:** choose the provider, give the key a name and paste it. For
   a LiteLLM gateway, also enter its address. Wait for the green "Connected"
   line, then click **Save**.
3. **Add a subscription:** switch on Claude or Codex, on the first screen or in
   **Settings**. Claude Code or Codex must be installed and signed in.
4. **Set your alerts** in **Settings → Alerts**, and allow notifications when
   macOS asks.
5. **Add more** with **+**. Click a row to see its details, or to change or remove
   that key. The arrow at the top checks everything now.

## Privacy

- **API keys** are stored only in your login Keychain, on this Mac and not in
  iCloud. Each key is sent only to the service it belongs to.
  [How keys are handled](SECURITY.md#how-keys-are-handled).
- **Your Claude and Codex sign-ins are never read.** KeySpend asks the installed
  tools for their limits, which makes no model call.
- **No telemetry.** The app contacts only the services you add, plus this
  repository to look for a newer version.
- **It isn't sandboxed**, because the sandbox would stop it from running Claude
  Code and Codex. [What it touches on your Mac](macos/README.md#what-it-reads-on-your-mac)
  is a short list.

## Good to know

- KeySpend starts at login. Turn that off in **System Settings → General →
  Login Items**.
- It refreshes when you open it, at launch, after sleep, and every 15 minutes
  while an alert is on.
- It shows only what a service reports. If there is no limit or reset date, it
  says so instead of guessing. The one exception is LiteLLM's monthly reset,
  which is marked with "~".
- Removing the app leaves your keys in the Keychain. Search for "KeySpend" in
  Keychain Access to delete them.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Please report security problems as
described in [SECURITY.md](SECURITY.md), not in a public issue.

KeySpend is an independent project, not affiliated with or endorsed by any of
the services it reads. Their names belong to their owners.

[MIT licence](LICENSE)
