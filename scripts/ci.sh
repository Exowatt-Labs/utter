#!/usr/bin/env bash
# CI for .woodpecker/ci.yaml (macOS agent). Runs the same on any Apple silicon Mac:
#   scripts/ci.sh build   swift build, after putting FluidAudio's binary artifact in the cache
#   scripts/ci.sh test    swift test without the Postgres tests (CI has no database)
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/ci-env.sh

flags=()
[ -z "${SWIFTPM_CACHE_PATH:-}" ] || flags+=(--cache-path "$SWIFTPM_CACHE_PATH")

case "${1:-}" in
  build)
    echo "macOS $(sw_vers -productVersion) $(uname -m), $(swift --version 2>&1 | head -1)"
    bash scripts/swiftpm-prefetch.sh
    swift build ${flags[@]+"${flags[@]}"}
    ;;
  test)
    export UTTER_SKIP_DB_TESTS=${UTTER_SKIP_DB_TESTS:-1}
    swift test ${flags[@]+"${flags[@]}"}
    ;;
  *)
    echo "usage: scripts/ci.sh build|test" >&2
    exit 2
    ;;
esac
