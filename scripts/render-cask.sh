#!/usr/bin/env bash
# Prints the Homebrew cask (Casks/utter.rb) for a release from packaging/utter.rb.in.
#
#   scripts/render-cask.sh <version> [sha256 | SHA256SUMS file]
#
# Without a second argument the sha256 of Utter-<version>-arm64.zip comes from dist/SHA256SUMS.
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "render-cask: $*" >&2; exit 1; }

[ $# -ge 1 ] || die "usage: scripts/render-cask.sh <version> [sha256 | SHA256SUMS]"
version=${1#v}
src=${2:-dist/SHA256SUMS}
zip=Utter-$version-arm64.zip

if [[ $src =~ ^[0-9a-f]{64}$ ]]; then
  sha=$src
else
  [ -f "$src" ] || die "$src not found"
  sha=$(awk -v f="$zip" '$2 == f || $2 == "*" f { print $1 }' "$src")
  [[ $sha =~ ^[0-9a-f]{64}$ ]] || die "no sha256 for $zip in $src"
fi
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version '$version' is not MAJOR.MINOR.PATCH"

sed -e "s/__VERSION__/$version/" -e "s/__SHA256__/$sha/" packaging/utter.rb.in
