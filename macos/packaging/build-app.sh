#!/usr/bin/env bash
# Builds KeySpend.app from the SwiftPM executable.
#
# Full Xcode is required (not just Command Line Tools): SwiftUI's @State and
# @Observable are macros whose plugins ship only inside Xcode.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${CONFIG:-release}"
# Built outside the repository.
APP="${KEYSPEND_APP:-$HOME/Applications/KeySpend.app}"
mkdir -p "$(dirname "$APP")"

if [ -d /Applications/Xcode.app ]; then
  export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
fi

if ! find "${DEVELOPER_DIR:-/Library/Developer/CommandLineTools}" \
     -name 'libSwiftUIMacros*' -print -quit 2>/dev/null | grep -q .; then
  echo "error: SwiftUI macro plugins not found." >&2
  echo "       Install Xcode, or set DEVELOPER_DIR to an Xcode that has them." >&2
  exit 1
fi

echo "==> Building ($CONFIG)"
cd "$ROOT"
# UNIVERSAL=1 (releases): Intel and Apple silicon in one app.
ARGS=(-c "$CONFIG" --product KeySpend)
[ -n "${UNIVERSAL:-}" ] && ARGS+=(--arch arm64 --arch x86_64)
swift build "${ARGS[@]}"

BIN="$(swift build "${ARGS[@]}" --show-bin-path)/KeySpend"
[ -f "$BIN" ] || { echo "error: binary not found at $BIN" >&2; exit 1; }

echo "==> Assembling bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/KeySpend"
# Debug symbols hold the full path of every source file, and with it the name
# of the user who built the app.
strip -S -x "$APP/Contents/MacOS/KeySpend"
cp "$ROOT/packaging/Info.plist" "$APP/Contents/Info.plist"
# AppIcon.icon is an Icon Composer document: open it in Xcode's Icon Composer
# to edit it. Its keys (CFBundleIconFile, CFBundleIconName) are in Info.plist.
xcrun actool "$ROOT/packaging/AppIcon.icon" --compile "$APP/Contents/Resources" \
  --app-icon AppIcon --platform macosx --minimum-deployment-target 26.0 \
  --output-partial-info-plist "$(mktemp)" >/dev/null
[ -f "$APP/Contents/Resources/Assets.car" ] || { echo "error: the app icon wasn't built" >&2; exit 1; }

# Where the app looks for newer releases (latest.json); see release.sh.
# Unset: no update checks.
if [ -n "${UPDATE_FEED_URL:-}" ]; then
  plutil -replace KeySpendUpdateFeedURL -string "$UPDATE_FEED_URL" "$APP/Contents/Info.plist"
fi

# SIGN_IDENTITY: a codesigning identity (name or SHA-1 from
# `security find-identity -v -p codesigning`). A stable identity keeps the
# Keychain from re-prompting after every update; see packaging/README.md.
# Unset falls back to ad-hoc, which is fine for local development only.
# Default, first one installed and valid: Developer ID Application, then
# Apple Development (free Apple ID "Personal Team" in Xcode), then the
# self-signed "KeySpend" certificate. The Apple-issued ones carry a Team ID,
# which is what lets the Keychain trust a new build without asking again;
# the self-signed one doesn't, so each new build asks once.
# Picked by SHA-1 so two certificates with the same name can't clash.
if [ -z "${SIGN_IDENTITY:-}" ]; then
  VALID="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  for name in "Developer ID Application:" "Apple Development:"; do
    SIGN_IDENTITY="$(printf '%s\n' "$VALID" | grep -F "\"$name" | head -1 | awk '{print $2}' || true)"
    [ -n "$SIGN_IDENTITY" ] && break
  done
  if [ -z "$SIGN_IDENTITY" ] &&
     security find-identity -p codesigning 2>/dev/null | grep -q '"KeySpend"'; then
    SIGN_IDENTITY="KeySpend"
  fi
fi
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
# Hardened runtime: other software can't load code into the app and read keys
# from its memory. Also required for notarization.
SIGN_FLAGS=(--force --deep --options runtime)
if [ "$SIGN_IDENTITY" = "-" ]; then
  echo "==> Signing (ad-hoc; Keychain will re-prompt after each rebuild)"
else
  echo "==> Signing as: $SIGN_IDENTITY"
  # A SHA-1 alone says nothing to the reader; show the certificate's name.
  NAME="$(security find-identity -p codesigning 2>/dev/null | grep -F "$SIGN_IDENTITY" | head -1 \
    | sed -E 's/^[^"]*"([^"]*)".*/\1/' || true)"
  echo "    (${NAME:-not in the keychain})"
  # Apple's timestamp service only countersigns Apple-issued certificates.
  case "$NAME" in
    "Developer ID Application"*) SIGN_FLAGS+=(--timestamp) ;;
  esac
fi
codesign "${SIGN_FLAGS[@]}" --sign "$SIGN_IDENTITY" "$APP"
codesign --verify --strict "$APP"

echo "==> Done: $APP"
echo "    open \"$APP\""
