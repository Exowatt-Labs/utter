#!/usr/bin/env bash
# Signs dist/Utter.app with the Developer ID, notarizes and staples it, and writes the release zip
# dist/Utter-<version>-arm64.zip (made after stapling, so the zip carries the ticket).
#
#   scripts/sign-and-notarize.sh <version> [--dry-run]
#
# Uses exo-macsign (rcodesign with a .p12 file; no keychain is read or written):
#   - $EXO_MACSIGN, else exo-macsign on PATH
#   - credentials from EXO_MACSIGN_* (CI secrets) or ~/.config/exowatt-apple-signing (local)
# exo-macsign signs every Mach-O inside out with the hardened runtime and a secure timestamp:
# first Contents/MacOS/utter (no entitlements), then the app with packaging/Utter.entitlements.
# --dry-run signs for real but sends nothing to Apple: never ship its output.
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "sign-and-notarize: $*" >&2; exit 1; }

[ $# -ge 1 ] || die "usage: scripts/sign-and-notarize.sh <version> [--dry-run]"
version=${1#v}
dry=""
[ "${2:-}" != --dry-run ] || dry=--dry-run

app=dist/Utter.app
zip=dist/Utter-$version-arm64.zip
[ -d "$app" ] || die "$app is missing: run scripts/build-app.sh first"

macsign=${EXO_MACSIGN:-$(command -v exo-macsign || true)}
[ -n "$macsign" ] && [ -x "$macsign" ] || die "exo-macsign not found (set EXO_MACSIGN or put it on PATH)"

"$macsign" doctor
rm -f "$zip"
# Apple's notary queue is sometimes slow; the CI repo timeout is set to match.
"$macsign" release "$app" \
  --entitlements packaging/Utter.entitlements \
  --identifier-prefix com.exowatt.utter \
  --zip "$zip" \
  --timeout "${NOTARY_TIMEOUT:-36000}" \
  $dry

codesign --verify --deep --strict --verbose=2 "$app"
# Captured first: under pipefail, `codesign | grep -q` can fail on EPIPE when grep stops early.
entitlements=$(codesign -d --entitlements - --xml "$app" 2>/dev/null)
[[ $entitlements == *com.apple.security.device.audio-input* ]] || die "the signed app lost the audio-input entitlement"
if [ -n "$dry" ]; then
  echo "sign-and-notarize: DRY RUN: $zip is NOT notarized, never ship it"
  exit 0
fi

# Check the zip the way a user's Mac will see it after download.
check=$(mktemp -d)
trap 'rm -rf "$check"' EXIT
ditto -x -k "$zip" "$check"
spctl -a -vv -t exec "$check/Utter.app"
xcrun stapler validate "$check/Utter.app"
echo "sign-and-notarize: $zip"
