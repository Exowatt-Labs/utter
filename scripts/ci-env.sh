# shellcheck shell=bash
# Sourced by scripts/ci.sh and scripts/release.sh: the macOS CI agent's tools, its Xcode, and a
# SwiftPM cache inside the workspace in CI (each CI run starts with an empty home directory).
for dir in /opt/roadrunner/bin /opt/homebrew/bin; do
  case ":$PATH:" in *":$dir:"*) ;; *) [ ! -d "$dir" ] || PATH="$PATH:$dir" ;; esac
done
export PATH
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
if [ -n "${CI:-}" ] && [ -z "${SWIFTPM_CACHE_PATH:-}" ]; then
  export SWIFTPM_CACHE_PATH="$PWD/.build/swiftpm-cache"
fi
