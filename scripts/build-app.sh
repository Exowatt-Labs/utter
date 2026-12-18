#!/usr/bin/env bash
# Builds dist/Utter.app for Apple silicon from this package.
#
#   scripts/build-app.sh [version]
#
# version: "0.1.0" or "v0.1.0" (default: $VERSION, then `git describe` of the newest v* tag, else
# 0.0.0). The app is ad-hoc signed so it runs on this Mac; scripts/sign-and-notarize.sh re-signs it
# with the Developer ID for release.
#
# Layout:
#   Contents/MacOS/UtterApp        the menu-bar app (CFBundleExecutable)
#   Contents/MacOS/utter           the CLI (Homebrew links it onto PATH)
#   Contents/Resources/*.bundle    SwiftPM resource bundles; Bundle.module looks in
#                                  Bundle.main.resourceURL first, and both executables live in
#                                  Contents/MacOS, so Bundle.main is the app for both.
#   Contents/Frameworks/           any @rpath library the executables link (none today)
#
# The app executable is not called "Utter": APFS is case-insensitive, so it would be the same
# file as the "utter" CLI.
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "build-app: $*" >&2; exit 1; }

version=${1:-${VERSION:-}}
if [ -z "$version" ]; then
  version=$(git describe --tags --match 'v[0-9]*' 2>/dev/null || echo 0.0.0)
fi
version=${version#v}
short=$(printf '%s' "$version" | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+' || true)
[ -n "$short" ] || die "version '$version' must start with MAJOR.MINOR.PATCH"

flags=(-c release --arch arm64)
[ -z "${SWIFTPM_CACHE_PATH:-}" ] || flags+=(--cache-path "$SWIFTPM_CACHE_PATH")

# Stamp the version into the code for the build (`utter version` works through Homebrew's symlink,
# where Bundle.main has no Info.plist), then put the file back as it was.
version_file=Sources/UtterCore/Version.swift
version_backup=$(mktemp)
cp "$version_file" "$version_backup"
trap 'cp "$version_backup" "$version_file"; rm -f "$version_backup"' EXIT
sed -i '' -E "s/(static let current = )\"[^\"]*\"/\1\"$version\"/" "$version_file"
grep -q "\"$version\"" "$version_file" || die "could not stamp $version into $version_file"

bash scripts/swiftpm-prefetch.sh
echo "build-app: swift build ${flags[*]} (Utter $version)"
nice -n 10 swift build "${flags[@]}"
cp "$version_backup" "$version_file"
bin=$(swift build "${flags[@]}" --show-bin-path)
for exe in UtterApp utter; do
  [ -x "$bin/$exe" ] || die "swift build made no $bin/$exe"
  [ "$(lipo -archs "$bin/$exe")" = arm64 ] || die "$exe is not arm64-only: $(lipo -archs "$bin/$exe")"
done

app=dist/Utter.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/UtterApp" "$bin/utter" "$app/Contents/MacOS/"
sed "s/__VERSION__/$short/g" packaging/Info.plist > "$app/Contents/Info.plist"
plutil -lint -s "$app/Contents/Info.plist"
printf 'APPL????' > "$app/Contents/PkgInfo"
cp packaging/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
# Apache-2.0 section 4: the license and notices travel with the binary.
cp LICENSE NOTICE THIRD_PARTY_NOTICES.md "$app/Contents/Resources/"

shopt -s nullglob
for b in "$bin"/*.bundle; do
  ditto "$b" "$app/Contents/Resources/$(basename "$b")"
  echo "build-app: resources $(basename "$b")"
done

# Embed whatever the executables load through @rpath: SwiftPM dynamic products
# (PackageFrameworks) and the toolchain's back-deployment Swift libraries. PhononTDT (Phonon's decoder)
# is a static library inside an xcframework, so it is linked into the executables.
toolchain_lib="$(dirname "$(xcrun --find swift)")/../lib"
embed() { # @rpath/<name> -> copied into Contents/Frameworks
  local name=$1 top=${1%%/*} src=""
  for dir in "$bin/PackageFrameworks" "$bin" "$toolchain_lib"/swift-*/macosx; do
    if [ -e "$dir/$top" ]; then src="$dir/$top"; break; fi
  done
  [ -n "$src" ] || die "cannot find @rpath/$name to embed"
  [ ! -e "$app/Contents/Frameworks/$top" ] || return 0
  mkdir -p "$app/Contents/Frameworks"
  ditto "$src" "$app/Contents/Frameworks/$top"
  echo "build-app: embedded $top"
}
for exe in "$app/Contents/MacOS/"*; do
  deps=$(otool -L "$exe" | awk 'NR > 1 && $1 ~ /^@rpath\// { sub(/^@rpath\//, "", $1); print $1 }')
  [ -n "$deps" ] || continue
  for dep in $deps; do embed "$dep"; done
  if ! otool -l "$exe" | grep -q '@executable_path/../Frameworks'; then
    install_name_tool -add_rpath @executable_path/../Frameworks "$exe"
  fi
done

# Ad-hoc signature, inside out, so the bundle is sealed and runs here. Not for distribution.
for f in "$app/Contents/Frameworks/"*; do codesign --force --sign - "$f"; done
codesign --force --sign - --identifier com.exowatt.utter.utter "$app/Contents/MacOS/utter"
codesign --force --sign - --entitlements packaging/Utter.entitlements "$app"
codesign --verify --deep --strict "$app"

echo "build-app: $app ($version, $(du -sh "$app" | cut -f1))"
