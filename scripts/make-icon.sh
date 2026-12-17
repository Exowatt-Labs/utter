#!/usr/bin/env bash
# Regenerates packaging/AppIcon.icns from packaging/icon/make-icon.swift.
# Only needed when the icon changes; the .icns is committed so builds don't depend on it.
set -euo pipefail
cd "$(dirname "$0")/.."

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swift packaging/icon/make-icon.swift "$work/icon-1024.png"

set="$work/AppIcon.iconset"
mkdir "$set"
for s in 16 32 128 256 512; do
  sips -z "$s" "$s" "$work/icon-1024.png" --out "$set/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2))
  sips -z "$d" "$d" "$work/icon-1024.png" --out "$set/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$set" -o packaging/AppIcon.icns
echo "wrote packaging/AppIcon.icns"
