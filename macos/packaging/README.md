# Packaging KeySpend (macOS)

Run from the `macos/` folder:

```bash
./packaging/build-app.sh            # → ~/Applications/KeySpend.app
```

All options are environment variables:

| Variable              | Default                     | Effect                                   |
|-----------------------|-----------------------------|------------------------------------------|
| `SIGN_IDENTITY`       | best installed (see below)  | Code-signing identity, see below         |
| `UPDATE_FEED_URL`     | unset (no update checks)    | `latest.json` checked at launch/Settings |
| `CONFIG`              | `release`                   | SwiftPM build configuration              |

## Code signing (stops the Keychain prompts)

Each Keychain item keeps a list of apps allowed to read it without asking.
macOS lists an app by its **Team ID** when an Apple-issued certificate signed
it, and by the **hash of that exact build** otherwise. "Always Allow" adds the
build it was clicked on. So:

| Signed with                          | Team ID | New build prompts? |
|--------------------------------------|---------|--------------------|
| ad-hoc (`--sign -`)                  | no      | yes, once per build |
| self-signed certificate              | no      | **yes**, once per build |
| Apple Development (free Apple ID)    | yes     | no                 |
| Developer ID Application (paid)      | yes     | no                 |

A self-signed certificate does **not** help: it has no Team ID, so the Keychain
still trusts each build by its hash. (Apple doesn't document this; it matches
what we measured on 2026-10-18 and several developer reports.)

`build-app.sh` picks the first valid one of: Developer ID Application, Apple
Development, the self-signed `KeySpend` certificate, ad-hoc. `SIGN_IDENTITY`
(a name or SHA-1) overrides that.

Switching to a Team-ID certificate costs a last round of dialogs per Mac. Click
**Open Anyway** on "KeySpend differs from previously opened versions" and
**Always Allow** on the Keychain prompt. In our test that took two successive
builds; after that, new builds opened with no dialogs. Keep using the same
team for every release afterwards.

### Option A — Developer ID (recommended for rollout)

Needs an Apple Developer Program membership (paid). In Xcode →
Settings → Accounts, create a **Developer ID Application** certificate. The
script picks it automatically, or name it:

```bash
security find-identity -v -p codesigning     # copy the exact name or SHA-1
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID1234)" \
  ./packaging/build-app.sh
```

The script adds the hardened runtime and a secure timestamp. To let the app
open without Gatekeeper warnings when downloaded, notarize and staple it:

```bash
ditto -c -k --keepParent "$HOME/Applications/KeySpend.app" "$TMPDIR/KeySpend.zip"
xcrun notarytool submit "$TMPDIR/KeySpend.zip" --keychain-profile <profile> --wait
xcrun stapler staple "$HOME/Applications/KeySpend.app"
```

(`<profile>` is created once with `xcrun notarytool store-credentials`.)

This is the right choice for a public release: the certificate is Apple-issued
and Gatekeeper trusts it on every Mac.

### Option B — Apple Development (free Apple ID, until Developer ID arrives)

Stops the Keychain prompts with no paid membership. Fine for development and
for an interim build; not a replacement for Option A.

1. Xcode → Settings → Accounts → add any Apple ID. Select its
   **(Personal Team)** → **Manage Certificates…** → **+** → **Apple Development**.
2. Add Apple's **WWDR G3** intermediate certificate if it's missing. Without it
   `security find-identity -v -p codesigning` reports `0 valid identities` and
   codesign fails with `unable to build chain` / `errSecInternalComponent`.
   Download **Worldwide Developer Relations - G3** from
   [apple.com/certificateauthority](https://www.apple.com/certificateauthority/)
   and double-click it to add it to the *login* keychain.
3. Check, then build (the script picks it automatically):

   ```bash
   security find-identity -v -p codesigning     # shows "Apple Development: …"
   ./packaging/build-app.sh
   ```

   The first build may ask to use the certificate's private key: **Always Allow**.

Limits:
- **Its name is the Apple ID's email address, and every signed app carries it.**
  Fine on your own Mac; `release.sh` refuses to publish it.
- The certificate belongs to one person's Apple ID. If it expires (after a
  year), is revoked, or that person leaves, every Mac asks once more.
- Apple intends development certificates for development, not distribution.
- Gatekeeper doesn't trust it for downloaded copies. Users need System Settings → Privacy &
  Security → **Open Anyway** (right-click → Open no longer works on macOS 15+).

### Check a build

```bash
codesign -dv --verbose=4 "$HOME/Applications/KeySpend.app" 2>&1 | grep -E 'Authority|TeamIdentifier|CDHash'
codesign -d -r- "$HOME/Applications/KeySpend.app"            # designated requirement
```

You want `TeamIdentifier=<your team>`. `TeamIdentifier=not set` (ad-hoc or
self-signed) means every new build will prompt again.

## Releasing

One repository holds everything: the code, the Homebrew cask in `Casks/` and the
update feed `latest.json`. The app checks that feed at launch and offers a
**Copy update command** button. Nothing installs itself.

```bash
VERSION=0.1.0 ./packaging/release.sh
```

It builds for Apple silicon and Intel, signs, zips, and writes
`Casks/keyspend.rb` and `latest.json`. It publishes nothing: it prints the three
steps to do next. Keep their order. The zip must be on GitHub before the cask and
feed are pushed, or users are offered a version they can't download.

| Variable | Default | Effect |
|---|---|---|
| `REPO` | the `origin` remote | `owner/name` on GitHub |
| `SIGN_IDENTITY` | best installed | Use the same team for every release |
| `NOTARY_PROFILE` | unset | Notarizes and staples; needs Developer ID |
| `NOTES` | unset | One line for `latest.json` |
| `ALLOW_EMAIL_IN_SIGNATURE` | unset | `1` releases although the certificate's name contains an email address |

Before zipping, it stops if the app contains the path of your home folder or a
certificate name with an email address. Without a Developer ID, release with
`SIGN_IDENTITY=-`: nothing personal is in the app, but the Keychain asks each user
once after every update.

Without notarization, users must allow the app once in System Settings → Privacy
& Security. The cask says so. It doesn't remove macOS's download check: that is
the user's decision.

The repository isn't named `homebrew-…`, so users add it with its full address:

```bash
brew tap vardhanak/keyspend https://github.com/vardhanak/KeySpend
```
