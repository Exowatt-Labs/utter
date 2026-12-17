#!/usr/bin/env bash
# Puts SwiftPM binary artifacts into SwiftPM's cache with curl before `swift build`.
#
# SwiftPM can hang forever downloading FluidAudio's NemoTextProcessing.xcframework.zip. With the
# file already in the cache (same checksum as FluidAudio's Package.swift), SwiftPM skips the
# download. Bump the list below together with FluidAudio.
#
# Usage: scripts/swiftpm-prefetch.sh [cache-dir]
#   cache-dir defaults to $SWIFTPM_CACHE_PATH, then ~/Library/Caches/org.swift.swiftpm
#   (pass the same directory to swift with --cache-path).
set -euo pipefail

cache=${1:-${SWIFTPM_CACHE_PATH:-$HOME/Library/Caches/org.swift.swiftpm}}
mkdir -p "$cache/artifacts"

# url sha256
artifacts=(
  "https://github.com/FluidInference/text-processing-rs/releases/download/v0.3.4/NemoTextProcessing.xcframework.zip fdfebc5ce0938624435aa217d5425394f0b946cc0dd47bd01b66917e671be851"
)

for entry in "${artifacts[@]}"; do
  url=${entry% *}
  sum=${entry#* }
  # SwiftPM names the cached file after the URL with every non-alphanumeric character as "_".
  dest="$cache/artifacts/$(printf '%s' "$url" | sed 's/[^A-Za-z0-9]/_/g')"
  if [ -f "$dest" ] && [ "$(shasum -a 256 "$dest" | cut -d' ' -f1)" = "$sum" ]; then
    echo "prefetch: cached $(basename "$url")"
    continue
  fi
  echo "prefetch: downloading $url"
  curl -fL --retry 5 --retry-delay 5 --connect-timeout 20 --max-time 900 -o "$dest.part" "$url"
  got=$(shasum -a 256 "$dest.part" | cut -d' ' -f1)
  if [ "$got" != "$sum" ]; then
    rm -f "$dest.part"
    echo "prefetch: checksum mismatch for $url (got $got, want $sum)" >&2
    exit 1
  fi
  mv "$dest.part" "$dest"
done
