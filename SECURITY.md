# Security

## Reporting a problem

Please don't open a public issue. Use
[Report a vulnerability](https://github.com/vardhanak/KeySpend/security/advisories/new)
on GitHub instead. Never include a real API key.

Fixes go into the latest release only.

## How keys are handled

- API keys are kept in one item in your login Keychain (service
  `io.github.vardhanak.KeySpend`): an encrypted file on this Mac, never in iCloud
  Keychain. Backups of the Mac, such as Time Machine, include that file.
- Keys are sent over HTTPS only, in the `Authorization` header, to the service
  they belong to. Redirects are refused, so a key never goes to another address.
- For a LiteLLM gateway, the address is first asked without the key whether it
  is one.
- A copied key stays on this Mac's clipboard (not offered to your other Apple
  devices), is marked so clipboard-history apps skip it, and is cleared after
  60 seconds or when the app quits.
- Error messages from services are cleaned of email addresses, keys and long
  tokens before they are shown.

## What is saved without encryption

In `~/Library/Application Support/KeySpend` and the app's preferences: the names
and server addresses you entered, your alert settings, and the last reading of
each entry. A reading can include your user id at the gateway or the email of
your Claude account. Never a key: a name or address that contains one is refused.

## Known limits

- The app isn't sandboxed: it has to run Claude Code and Codex.
- The login Keychain asks before another app reads the item, but it doesn't stop
  other software running as you from creating an item with the same name first.
- The login Keychain is unlocked while you are logged in, also when the screen is
  locked.
- Releases aren't notarized by Apple yet. The Homebrew cask checks the
  download's SHA-256.
