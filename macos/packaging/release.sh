#!/usr/bin/env bash
# Builds a release. One GitHub repository holds everything: the code, the
# Homebrew cask (Casks/) and the update feed (latest.json).
#
#   VERSION=0.1.0 ./packaging/release.sh
#
# Writes, but does not publish:
#   <release dir>/KeySpend-<version>.zip   attach to the GitHub release
#   Casks/keyspend.rb, latest.json         commit once the zip is up
# <release dir> is ~/Library/Developer/KeySpend/release, or
# KEYSPEND_RELEASE_DIR.
#
# Optional:
#   REPO           owner/name on GitHub (default: from the "origin" remote)
#   SIGN_IDENTITY  see packaging/README.md; use the same one every release
#   NOTARY_PROFILE notarytool keychain profile: notarizes and staples (needs a
#                  Developer ID certificate)
#   NOTES          one line for latest.json
#   ALLOW_EMAIL_IN_SIGNATURE=1  release although the certificate's name, which
#                  every download carries, contains an email address
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOP="$(cd "$ROOT/.." && pwd)"
: "${VERSION:?Set VERSION, e.g. VERSION=0.1.0}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "error: VERSION must look like 1.2.3" >&2; exit 1; }
if [ -z "${REPO:-}" ]; then
  REPO="$(git -C "$TOP" remote get-url origin 2>/dev/null | sed -nE 's#^.*github\.com[:/]([^/]+/[^/]+)$#\1#p' | sed 's/\.git$//' || true)"
fi
[[ "$REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || { echo "error: set REPO=owner/name (no GitHub 'origin' remote found)" >&2; exit 1; }

URL="https://github.com/$REPO/releases/download/v$VERSION/KeySpend-$VERSION.zip"
export UPDATE_FEED_URL="https://raw.githubusercontent.com/$REPO/main/latest.json"

PLIST="$ROOT/packaging/Info.plist"
CURRENT="$(plutil -extract CFBundleShortVersionString raw "$PLIST")"
# The same version is allowed: the first release, or a rebuild before upload.
python3 - "$VERSION" "$CURRENT" <<'PY' || { echo "error: VERSION $VERSION is lower than $CURRENT" >&2; exit 1; }
import sys
p = lambda v: [int(x) for x in v.split(".")]
sys.exit(0 if p(sys.argv[1]) >= p(sys.argv[2]) else 1)
PY

echo "==> Version $CURRENT -> $VERSION"
if [ "$VERSION" != "$CURRENT" ]; then
  BUILD="$(( $(plutil -extract CFBundleVersion raw "$PLIST") + 1 ))"
  # Edited in place, so the file's comments and layout stay.
  python3 - "$PLIST" "$VERSION" "$BUILD" <<'PY'
import re, sys
path, version, build = sys.argv[1:4]
text = open(path).read()
for key, value in (("CFBundleShortVersionString", version), ("CFBundleVersion", build)):
    text, n = re.subn(rf"(<key>{key}</key>\s*<string>)[^<]*", rf"\g<1>{value}", text)
    assert n == 1, key
open(path, "w").write(text)
PY
fi

OUT="${KEYSPEND_RELEASE_DIR:-$HOME/Library/Developer/KeySpend/release}"
mkdir -p "$OUT"
# Not the copy in ~/Applications: a release leaves the installed app alone.
export KEYSPEND_APP="$OUT/KeySpend.app"
UNIVERSAL=1 "$ROOT/packaging/build-app.sh"

# Everyone who downloads the app can read these.
SIGNER="$(codesign -dv --verbose=4 "$KEYSPEND_APP" 2>&1 | grep '^Authority=' || true)"
if [[ "$SIGNER" == *@* && -z "${ALLOW_EMAIL_IN_SIGNATURE:-}" ]]; then
  echo "error: the signing certificate's name contains an email address, and every" >&2
  echo "       download would carry it. Use a Developer ID certificate, or sign without" >&2
  echo "       a name: SIGN_IDENTITY=- (the Keychain then asks once after each update)." >&2
  echo "       To release anyway: ALLOW_EMAIL_IN_SIGNATURE=1" >&2
  exit 1
fi
if grep -rqaF "$HOME" "$KEYSPEND_APP"; then
  echo "error: the app contains the path of your home folder ($HOME)" >&2
  exit 1
fi

ZIP="$OUT/KeySpend-$VERSION.zip"
pack() { rm -f "$ZIP"; ditto -c -k --keepParent "$KEYSPEND_APP" "$ZIP"; }
pack
if [ -n "${NOTARY_PROFILE:-}" ]; then
  echo "==> Notarizing"
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$KEYSPEND_APP"
  pack
fi

mkdir -p "$TOP/Casks"
python3 - "$ROOT/packaging/keyspend.rb.template" "$TOP" "$VERSION" "$URL" "https://github.com/$REPO" \
  "$(shasum -a 256 "$ZIP" | cut -d' ' -f1)" "${NOTARY_PROFILE:-}" "${NOTES:-}" <<'PY'
import json, sys
template, top, version, url, homepage, sha, notarized, notes = sys.argv[1:9]
first_open = "" if notarized else """\
    This build isn't notarized by Apple, so macOS blocks it the first time.
    To allow it, open the app once, then choose Open Anyway in
    System Settings > Privacy & Security.

"""
cask = open(template).read()
cask_url = url.replace(version, "#{version}")  # as Homebrew's audit wants it
for name, value in (("VERSION", version), ("SHA256", sha), ("URL", cask_url), ("HOMEPAGE", homepage), ("FIRST_OPEN", first_open)):
    cask = cask.replace("{{" + name + "}}", value)
open(f"{top}/Casks/keyspend.rb", "w").write(cask)
feed = {"version": version, "url": url, "notes": notes or None}
open(f"{top}/latest.json", "w").write(json.dumps(feed, indent=2) + "\n")
PY

cat <<MSG
==> Release $VERSION is ready, nothing is published yet. In this order:
    1. git commit the version change in macos/packaging/Info.plist (if any) and push
    2. gh release create v$VERSION "$ZIP" --repo $REPO --title "v$VERSION" --generate-notes
    3. git commit Casks/keyspend.rb and latest.json, and push
    The last step is what offers the version to users, so the zip must be up first.
MSG
