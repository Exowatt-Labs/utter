# Utter: guide for agents and contributors

Utter is a macOS menu-bar dictation app (Apple Silicon, macOS 15+), a CLI (`utter`) and an MCP
server (`utter mcp`). Swift package, swift-tools 6.0.

## Layout

- `Sources/UtterCore`: everything shared by app, CLI and MCP; no AppKit. Config, Paths,
  Dictionary (corrector, prompt builder), Store (Postgres), Engines, Pipeline, Control socket,
  Cleanup.
- `Sources/UtterApp`: the AppKit menu-bar app. SwiftPM product `UtterApp`, shipped as
  `Utter.app/Contents/MacOS/UtterApp` (product names `Utter` and `utter` would collide on
  case-insensitive volumes).
- `Sources/utter`: the CLI and `MCP/`.
- `Sources/CWhisper`: whisper.cpp + ggml (Metal, Accelerate).
- `Tests/UtterCoreTests`: unit tests in swift-testing (`import Testing`; XCTest needs full Xcode).
  Store tests need Postgres and skip without it.
- `scripts/`, `packaging/`: app bundle, signing, notarization, cask.

More in [docs/architecture.md](docs/architecture.md).

## Develop

```sh
swift build                       # all targets
swift run UtterApp                # the app
swift run utter --help
swift test --filter ConfigTests   # run the tests for what you changed
```

- `UTTER_HOME=/some/dir` moves config and app data under one directory (tests, a second instance).
- Postgres: native only, never containers. By default Utter runs its own cluster with the Homebrew
  `postgresql@18` binaries (`ManagedPostgres`: Application Support, Unix socket only); a
  `history.databaseURL` points it at a server instead. Store tests use a server on localhost:5432
  and a throwaway database named `utter_test_<something>` that they drop.
- Never use the macOS Keychain. Secrets live in 0600 files or env vars (`UTTER_OPENAI_API_KEY`).
- This repo is public: no internal hostnames, IPs, keys, people's names or private word lists in
  code, tests, fixtures or docs.
- Code borrowed from MIT projects keeps its notice in a header comment and in
  `THIRD_PARTY_NOTICES.md`. Never copy GPL/AGPL code.
- Commits need a DCO sign-off (`git commit -s`).
- Keep code plain and small; comments say why, not what. Times shown to users are US Eastern.

## CI/CD

Builds run on Roadrunner (Woodpecker + Dagger), on its macOS lane, from `.woodpecker/`:
`ci.yaml` builds and tests on push to main, `release.yaml` builds, signs, notarizes, publishes and
bumps the Homebrew cask on `v*` tags. Check builds with `gh rr status`, `gh rr watch` and
`gh rr logs`. Do not use GitHub Actions unless Roadrunner fails after a real attempt.
