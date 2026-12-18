# Releasing Utter

A release is a pushed `v*` tag. CI builds `Utter.app` on an Apple silicon Mac, signs it with
Exowatt's Developer ID, has Apple notarize it, publishes `Utter-<version>-arm64.zip` and
`SHA256SUMS` as a GitHub release, and points the Homebrew cask at it.

```sh
git tag -a v0.2.0 -m "Utter 0.2.0" && git push origin v0.2.0
```

Users get it with:

```sh
brew install --cask exowatt-labs/exowatt/utter     # first time
brew upgrade --cask utter                          # later
```

## Tags

| Tag | What happens |
|---|---|
| `vMAJOR.MINOR.PATCH` (`v0.2.0`) | build, sign, notarize, GitHub release, cask in `Exowatt-Labs/homebrew-exowatt` |
| `vMAJOR.MINOR.PATCH-<anything>` (`v0.2.0-rc1`) | rehearsal: build, sign and notarize for real, publish nothing |

Delete a rehearsal tag when you are done with it: `git push origin :refs/tags/v0.2.0-rc1`.

## The pieces

| File | Does |
|---|---|
| `scripts/build-app.sh [version]` | `swift build -c release --arch arm64`, then assembles `dist/Utter.app` (ad-hoc signed, runs locally) |
| `scripts/sign-and-notarize.sh <version>` | Developer ID signature with the hardened runtime, notarization, stapling, `dist/Utter-<version>-arm64.zip`, Gatekeeper check of the zip |
| `scripts/render-cask.sh <version> [sha256 \| SHA256SUMS]` | prints `Casks/utter.rb` from `packaging/utter.rb.in` |
| `scripts/release.sh <tag> [build\|sign\|publish\|tap\|all]` | the release, step by step; CI runs one step per pipeline step |
| `scripts/ci.sh build\|test` | push CI |
| `scripts/swiftpm-prefetch.sh` | downloads SwiftPM binary artifacts with curl first (see below) |
| `scripts/make-icon.sh` | regenerates `packaging/AppIcon.icns` from `packaging/icon/make-icon.swift` |
| `packaging/Info.plist` | bundle id `com.exowatt.utter`, `LSUIElement`, microphone text, macOS 15 minimum (phonon-coreml needs it); `__VERSION__` comes from the tag |
| `packaging/Utter.entitlements` | `com.apple.security.device.audio-input`, the one hardened-runtime exception the app needs |
| `.woodpecker/ci.yaml`, `.woodpecker/release.yaml` | the CI pipelines (Woodpecker) |

### The app bundle

```
Utter.app/Contents/
  Info.plist
  MacOS/UtterApp            the menu-bar app (CFBundleExecutable)
  MacOS/utter               the CLI; the cask links it as `utter` on PATH
  Resources/AppIcon.icns
  Resources/*.bundle        SwiftPM resource bundles (Bundle.module finds them here)
  Frameworks/               libraries the executables load through @rpath (the Swift
                            back-deployment library libswiftCompatibilitySpan); Phonon's decoder
                            (PhononTDT.xcframework) is a static library linked into both executables
```

The app executable is `UtterApp`, not `Utter`: APFS is case-insensitive by default, so
`MacOS/Utter` and `MacOS/utter` would be the same file. Users never see the executable name.

`build-app.sh` writes the version into `Sources/UtterCore/Version.swift` for the build and puts
the file back afterwards, so `utter version` is right even when run through Homebrew's symlink.

## Signing and notarization

Signing uses `exo-macsign`, which drives `rcodesign` with the Developer ID `.p12` **file**. It never
reads or writes a keychain. It signs every Mach-O inside out with the hardened runtime and a secure
timestamp: the CLI and libraries without entitlements, the app with
`packaging/Utter.entitlements`. Then it notarizes, staples, zips with `ditto`, unzips the zip again
and checks it as a downloaded app (`spctl` must say `Notarized Developer ID`).

Credentials come from the environment (`EXO_MACSIGN_P12_BASE64`, `EXO_MACSIGN_P12_PASSWORD`,
`EXO_MACSIGN_ASC_KEY_P8_BASE64`, `EXO_MACSIGN_ASC_KEY_ID`, `EXO_MACSIGN_ASC_ISSUER`,
`EXO_MACSIGN_TEAM_ID`) or from exo-macsign's config directory on the signing Mac.

Check a published build on any Mac:

```sh
curl -LO https://github.com/Exowatt-Labs/utter/releases/download/v0.2.0/Utter-0.2.0-arm64.zip
ditto -x -k Utter-0.2.0-arm64.zip . && spctl -a -vv Utter.app && xcrun stapler validate Utter.app
```

## CI

Both pipelines run on the macOS agent (labels `platform: darwin/arm64`, `tier: macos`), which runs
one workflow at a time and never takes pull requests.

- `ci.yaml`: on every push to `main` (and on demand), `swift build` and `swift test` with
  `UTTER_SKIP_DB_TESTS=1` (the agent has no Postgres).
- `release.yaml`: on `v*` tags. Steps `build`, `sign`, `publish`, `tap` (each one is
  `scripts/release.sh <tag> <step>`). The signing secrets go to `sign` only; the GitHub token
  (`github_release_token`, tag events only) to `publish` and `tap`. The release and the cask
  commit are made by the CI bot account.

Apple's notary service usually answers in a minute, but it has taken hours. The repo's pipeline
timeout is 720 minutes and `sign-and-notarize.sh` waits up to 10 hours (`NOTARY_TIMEOUT`, seconds).

Status: `gh rr status`, `gh rr watch`, `gh rr logs` (the `gh roadrunner` extension).

### FluidAudio's binary artifact

SwiftPM can hang forever downloading FluidAudio's `NemoTextProcessing.xcframework.zip`.
`scripts/swiftpm-prefetch.sh` downloads it with curl, checks its sha256 and puts it in SwiftPM's
artifacts cache, so SwiftPM finds it there. `build-app.sh` and `ci.sh` run it first. When FluidAudio
is bumped, update the URL and checksum in that script from FluidAudio's `Package.swift`.

## Releasing from a Mac when CI is down

Same steps, on an Apple silicon Mac with Xcode, `gh` (signed in, with push access to the repo
and the tap), `exo-macsign` and its credentials:

```sh
git fetch --tags && git checkout v0.2.0
scripts/release.sh v0.2.0            # build, sign, publish, tap
```

Each step can be run on its own (`scripts/release.sh v0.2.0 sign`). `publish` uploads to an
existing release with `--clobber`, and `tap` does nothing if the cask is already current, so a step
can be repeated.

## The cask

`Casks/utter.rb` in [Exowatt-Labs/homebrew-exowatt](https://github.com/Exowatt-Labs/homebrew-exowatt)
is written by the `tap` step through the GitHub contents API; never edit it by hand. Change
`packaging/utter.rb.in` instead. It installs `Utter.app`, links the CLI, quits the app on
uninstall, and `brew uninstall --zap --cask utter` also removes the config, app data, models and
preferences. The history database stays in Postgres; drop it yourself with `dropdb utter`.

Homebrew 6+ only loads casks from taps you trust. Installing with the full name
(`exowatt-labs/exowatt/utter`) trusts that one cask, so later `brew upgrade --cask utter` works.

Homebrew quarantines what it downloads, so the first launch shows macOS's "downloaded from the
Internet" prompt. Opening the app answers it; until then, running `utter` in a terminal shows
the same prompt and waits for it.
