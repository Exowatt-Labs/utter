#!/usr/bin/env bash
# Cuts an Utter release from a pushed v* tag. CI (.woodpecker/release.yaml) runs the steps one at a
# time; run locally without a step, it runs them all the same way (the fallback when CI is down).
#
#   scripts/release.sh <tag> [build|sign|publish|tap|all]
#
#   build    dist/Utter.app from the tagged commit (scripts/build-app.sh)
#   sign     Developer ID, notarize, staple: dist/Utter-<version>-arm64.zip + dist/SHA256SUMS
#   publish  GitHub release <tag> with the zip and SHA256SUMS (gh: GH_TOKEN or your gh login)
#   tap      Casks/utter.rb in the Homebrew tap, written with the GitHub contents API
#
# Only a final tag (vMAJOR.MINOR.PATCH) is published. A tag with a suffix (v0.2.0-rc1) is a
# rehearsal: build and sign (notarized for real) run; publish and tap do nothing.
# Env: UTTER_REPO (default Exowatt-Labs/utter), UTTER_TAP (default Exowatt-Labs/homebrew-exowatt).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/ci-env.sh

die() { echo "release: $*" >&2; exit 1; }

[ $# -ge 1 ] || die "usage: scripts/release.sh <tag> [build|sign|publish|tap|all]"
tag=$1
step=${2:-all}
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]] || die "tag '$tag' must look like v1.2.3 or v1.2.3-rc1"
version=${tag#v}
repo=${UTTER_REPO:-Exowatt-Labs/utter}
tap_repo=${UTTER_TAP:-Exowatt-Labs/homebrew-exowatt}
zip=dist/Utter-$version-arm64.zip

final() { [[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; }

build() {
  local want
  # CI's tag checkout may not create the tag ref; it names the commit instead.
  want=$(git rev-parse -q --verify "refs/tags/$tag^{commit}" || echo "${CI_COMMIT_SHA:-}")
  [ -n "$want" ] || die "no tag $tag in this checkout"
  [ "$(git rev-parse HEAD)" = "$want" ] || die "HEAD is not $tag: check out the tag first"
  [ -z "$(git status --porcelain --untracked-files=no)" ] || die "the checkout has local changes"
  bash scripts/build-app.sh "$version"
}

sign() {
  bash scripts/sign-and-notarize.sh "$version"
  (cd dist && shasum -a 256 "$(basename "$zip")" > SHA256SUMS)
  cat dist/SHA256SUMS
}

publish() {
  if ! final; then echo "release: $tag is a rehearsal tag: no GitHub release"; return; fi
  [ -f "$zip" ] && [ -f dist/SHA256SUMS ] || die "run the sign step first"
  if gh release view "$tag" --repo "$repo" >/dev/null 2>&1; then
    gh release upload "$tag" "$zip" dist/SHA256SUMS --repo "$repo" --clobber
  else
    gh release create "$tag" "$zip" dist/SHA256SUMS --repo "$repo" --verify-tag \
      --title "Utter $version" --generate-notes
  fi
  gh release view "$tag" --repo "$repo" --json url -q .url
}

tap() {
  if ! final; then echo "release: $tag is a rehearsal tag: tap unchanged"; return; fi
  local path=Casks/utter.rb sha current
  bash scripts/render-cask.sh "$version" > dist/utter.rb
  # On a 404 gh prints the error body to stdout, so keep only a real blob sha.
  sha=$(gh api "repos/$tap_repo/contents/$path" -q .sha 2>/dev/null || true)
  [[ $sha =~ ^[0-9a-f]{40}$ ]] || sha=""
  if [ -n "$sha" ]; then
    current=$(gh api "repos/$tap_repo/contents/$path" -q .content | base64 -d)
    if [ "$current" = "$(cat dist/utter.rb)" ]; then
      echo "release: $tap_repo $path is already $version"
      return
    fi
  fi
  local args=(-X PUT "repos/$tap_repo/contents/$path" -f message="utter $version"
    -f content="$(base64 < dist/utter.rb | tr -d '\n')")
  [ -z "$sha" ] || args+=(-f sha="$sha")
  gh api "${args[@]}" -q .commit.html_url
  local url
  url="https://github.com/$repo/releases/download/$tag/$(basename "$zip")"
  curl -fsIL -o /dev/null "$url" ||
    echo "release: warning: $url is not publicly downloadable yet (is $repo public?)" >&2
}

case "$step" in
  build | sign | publish | tap) "$step" ;;
  all)
    # One statement each: inside an && list bash would ignore set -e in the functions.
    build
    sign
    publish
    tap
    ;;
  *) die "unknown step '$step' (build, sign, publish, tap or all)" ;;
esac
