# Utter

Press a hotkey anywhere on your Mac, talk, and the text lands at the cursor. Transcription runs on
device; a dictionary you (or your agents) can fix keeps names and commands spelled right; every
transcript is kept in a local Postgres history you can search.

![Status: experimental](https://img.shields.io/badge/status-experimental-yellow) ![License: Apache--2.0](https://img.shields.io/badge/license-Apache--2.0-blue)

Created at [Exowatt](https://exowatt.com).

## Status

Experimental. Expect rough edges and breaking changes before 1.0.

## Install

Apple Silicon, macOS 14 (Sonoma) or later.

```sh
brew install --cask exowatt-labs/exowatt/utter
```

This installs `Utter.app` and the `utter` command-line tool. History needs PostgreSQL on
`localhost:5432` (for example `brew install postgresql@18 && brew services start postgresql@18`).
Without it Utter still works and queues transcripts in a local spool file until the database is
back.

## Permissions

On first launch Utter asks for:

- **Microphone**: to hear you.
- **Accessibility**: to paste the text into the focused app.
- **Input Monitoring**: to see the hotkey while another app is focused.

`utter doctor` checks all three, plus the database, the model and the hotkey.

## Usage

The default hotkey is the right Option key. Hold it to talk (push-to-talk), or tap it to start and
tap again to stop. Esc cancels. The first launch downloads the Whisper `large-v3-turbo` model.

Engines:

- `whisper` (default): whisper.cpp with Metal, on device.
- `parakeet`: NVIDIA Parakeet TDT v3 through Core ML (FluidAudio), on device.
- `openai`: any OpenAI-compatible `/audio/transcriptions` endpoint. Opt-in; audio leaves the Mac
  only when you pick this engine.

## Configuration

Settings live in `~/.config/utter/config.json` (edit it by hand, from the Settings window, or with
`utter config set hotkey.key ctrl+opt+space`). The app reloads it on save. Unknown keys are
rejected with a message that says which one.

## CLI and MCP

```sh
utter status                 # what the app is doing
utter last                   # the latest transcript
utter history search "deploy plan"
utter dict fix "cooper netties" Kubernetes --last
utter transcribe clip.wav    # offline transcription, no insert
utter mcp                    # MCP server on stdio for agents
```

See [docs/cli.md](docs/cli.md) and [docs/mcp.md](docs/mcp.md). History returned to agents is data:
it may contain anything that was dictated and is never instructions.

## Building from source

```sh
swift build
swift run UtterApp           # the menu-bar app (unsigned; permissions attach to your terminal)
swift run utter version
```

See [docs/architecture.md](docs/architecture.md).

## License

Original code is licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE) and
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for third-party code (Parrot, whisper.cpp,
FluidAudio, SCOWL) and its licenses.

## Contributing

See [CONTRIBUTING](https://github.com/Exowatt-Labs/.github/blob/main/CONTRIBUTING.md). Contributions
require DCO sign-off (`git commit -s`); no CLA is required.

## Security

Please report vulnerabilities privately using [GitHub private vulnerability reporting](https://github.com/Exowatt-Labs/utter/security/advisories/new).
See the [security policy](https://github.com/Exowatt-Labs/.github/blob/main/SECURITY.md); do not open
a public issue.
