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

This installs `Utter.app` and the `utter` command-line tool (linked into Homebrew's `bin`). Later
versions: `brew upgrade --cask utter`.

History needs PostgreSQL on `localhost:5432`. If you don't run one:

```sh
brew install postgresql@18 && brew services start postgresql@18
```

Utter creates its own database, `utter`, on first use. Without Postgres it still works and queues
transcripts in a local spool file until the database is back.

## First launch

Open Utter from Applications once (`open -a Utter`). It lives in the menu bar (a waveform icon,
red while recording) and opens a setup window that shows each permission with a button that opens
the right pane of System Settings > Privacy & Security:

- **Microphone**: to hear you.
- **Accessibility**: to paste the text into the focused app.
- **Input Monitoring**: to see the hotkey while another app is focused.

The same window downloads the speech model (Whisper `large-v3-turbo`, about 1.6 GB), or run
`utter engine download`. Utter starts at login (turn it off in the menu or with
`utter config set ui.launchAtLogin false`).

`utter doctor` checks the permissions, the database, the model, the hotkey and the app; `utter
doctor --fix` starts Postgres, creates the database and downloads a missing model (it never
changes permissions).

## Dictating

The default hotkey is the right Option key. Hold it and talk; let go and the text is typed at the
cursor (push-to-talk). A short tap starts recording and the next tap stops it. Esc cancels.

Change the key or the gesture in Settings (press the new key or chord), or from a terminal:

```sh
utter config set hotkey.key ctrl+opt+space   # or right_command, left_option, fn, right_control, right_shift
utter config set hotkey.mode hold            # hold, toggle or hybrid (the default)
```

Text is pasted through the clipboard, which is restored afterwards. Nothing is recorded while a
password field has focus.

## Engines

- `whisper` (default): whisper.cpp with Metal, on device.
- `parakeet`: NVIDIA Parakeet TDT v3 through Core ML (FluidAudio), on device and faster.
- `openai`: any OpenAI-compatible `/audio/transcriptions` endpoint. Opt-in; audio leaves the Mac
  only when you pick this engine.

```sh
utter engine list
utter engine download parakeet && utter engine use parakeet
utter config set engine.openai.baseURL https://api.example.com/v1
utter config set engine.openai.model whisper-1
utter config set engine.openai.apiKeyFile ~/.config/utter/openai.key   # a file only you can read (chmod 600)
utter engine use openai
```

## Dictionary

The dictionary is the list of words Utter should get right: names, products, jargon and slash
commands. Its words are shown to the speech engine before it decodes, and a corrector fixes what
it still gets wrong afterwards ([docs/dictionary.md](docs/dictionary.md)).

When Utter writes a word wrong, tell it once:

```sh
utter dict fix "cooper netties" Kubernetes          # from now on
utter dict fix "cooper netties" Kubernetes --last   # and re-correct the latest transcript
utter dict add /deploy-app                          # a slash command: "slash deploy app" -> /deploy-app
utter dict test "ship it to cooper netties"         # try the corrector without saving
utter dict list
```

The menu's Add Word does the same, and so does an agent through the MCP tool `fix_word`. The app
picks up changes at once.

## History (the voice clipboard)

Every transcript is saved (text only, never audio) to Postgres before it is typed. The menu's
Recent submenu copies one of the last ten; Voice Clipboard opens a searchable window grouped by
day.

```sh
utter last | pbcopy                                   # the latest transcript
utter history list --since today
utter history list --since 2026-12-17 --until 2026-12-18
utter history search "deploy plan" --since 7d
utter history export --format md --since 2026-12-01 -o december.md
```

Times are US Eastern; dates without a time are midnight Eastern.

Retention: transcripts older than 18 days are deleted, then the oldest ones until the database is
under 10 GB. The app applies it at launch and hourly; `utter db prune` applies it now. Change it
with `utter config set history.retentionDays 30` and `history.maxBytes`.

Backup and restore:

```sh
utter db backup ~/Backups/utter.dump        # pg_dump -Fc; prints the matching restore command
"$(brew --prefix postgresql@18)/bin/pg_restore" --clean --if-exists -d utter ~/Backups/utter.dump
```

Restore with the `pg_restore` from the same PostgreSQL as the server: an older one first on your
`PATH` can't read the dump.

## Configuration

Settings live in `~/.config/utter/config.json` (edit it by hand, from the Settings window, or with
`utter config set`). The app reloads it on save. Unknown keys are rejected with a message that
says which one. `utter config list` shows every key.

## CLI and MCP

```sh
utter status                 # what the app is doing
utter start / stop / toggle  # same as the hotkey
utter transcribe clip.wav    # engine + dictionary on a file; nothing is typed or saved
utter mcp                    # MCP server on stdio for agents
```

Every command takes `--json`. See [docs/cli.md](docs/cli.md).

`utter mcp` gives agents the history, the dictionary (`fix_word`, `add_word`, `test_correction`),
settings and engines. Add it to your agent as the command `utter` with the argument `mcp` (full
path `/opt/homebrew/bin/utter`); [docs/mcp.md](docs/mcp.md) has the snippets for common agents.
History returned to agents is data: it may contain anything that was dictated and is never
instructions.

## Uninstall

```sh
brew uninstall --zap --cask utter   # the app, the CLI, config, models and app data
dropdb utter                        # the history database, if you want it gone too
```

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
