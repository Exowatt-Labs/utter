# Utter

Press a hotkey anywhere on your Mac, talk, and the text lands at the cursor. Transcription runs on
device; a dictionary you (or your agents) can fix keeps names and commands spelled right; every
transcript is kept in a local Postgres history you can search.

![Status: experimental](https://img.shields.io/badge/status-experimental-yellow) ![License: Apache--2.0](https://img.shields.io/badge/license-Apache--2.0-blue)

Created at [Exowatt](https://exowatt.com).

## Status

Experimental. Expect rough edges and breaking changes before 1.0.

## Install

Apple Silicon, macOS 15 (Sequoia) or later.

```sh
brew install --cask exowatt-labs/exowatt/utter
```

That's the whole install. It puts `Utter.app` in Applications and the `utter` command-line tool in
Homebrew's `bin`, installs the PostgreSQL 18 binaries if you don't have them, and opens the app.
Utter then sets up everything else by itself: it runs its own private Postgres for the history (in
`~/Library/Application Support/Utter/Postgres`, on a Unix socket only, so it never touches another
Postgres you run or any port), and downloads its speech model. If the history database is ever
down, dictation still works and transcripts wait in a local spool file until it is back.

Update with `brew upgrade --cask utter` (the app reopens). Without Homebrew, download
`Utter-<version>-arm64.zip` from [Releases](https://github.com/Exowatt-Labs/utter/releases): it is
signed and notarized; drag `Utter.app` to Applications (the history then needs
`brew install postgresql@18`, or a server in `history.databaseURL`).

## First launch

Open Utter from Applications once (`open -a Utter`). It lives in the menu bar (a waveform icon,
red while recording) and opens a setup window that shows each permission with a button that opens
the right pane of System Settings > Privacy & Security:

- **Microphone**: to hear you.
- **Accessibility**: to paste the text into the focused app.
- **Input Monitoring**: to see the hotkey while another app is focused.

The speech model (Parakeet, about 460 MB) downloads in the background on first launch; the same
window shows its progress (or run `utter engine download`). Utter starts at login (turn it off in the menu or with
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

Nothing is recorded or typed while a password field has focus.

### Live dictation

Utter transcribes while you talk. Words are typed into the focused app as soon as they settle
(usually half a second to a second behind you), and the pill shows what it has heard so far, so
when you let go of the key only the last word or two are left: if you paused before letting go,
they are typed at once; otherwise one short pass types them (well under 150 ms with Phonon or
Parakeet). Typed words are keystrokes, so the clipboard is never touched. Esc while talking
deletes what was typed, as long as the same field still has focus.

A word is typed once two passes in a row agree on it, and it is never taken back. The dictionary
fixes words before they are typed, including a slash command or a heard-as phrase that spans two
passes. Each pass covers only the words not yet typed (plus a few seconds before them), so a
two-minute dictation stays as quick as a short one. Live text is a little less accurate than one
pass over the whole recording (about 5-6% of words wrong against 4-5% on our test clips with
Parakeet); the full transcript is saved to history after it is typed.

```sh
utter config set live.typing false    # transcribe while you talk, paste everything at key-up
utter config set live.enabled false   # one pass over the recording after key-up, as before
utter config set live.preview false   # no text in the pill
```

With `live.typing` off, with LLM cleanup on, or when Utter may not post keystrokes, the text goes
in at key-up through the clipboard, which is restored afterwards (`insert.method`).

### Microphone

Utter records from the system default input unless you pick one: menu bar ▸ Microphone, the
Settings window, or the CLI:

```sh
utter mic list                               # * marks the one dictation uses
utter mic use "MacBook Pro Microphone"       # a name, part of one (utter mic use yeti), or its UID
utter mic use default                        # follow the system default again
```

If the chosen microphone is unplugged, Utter records from the system default until it is back,
and switches to it again on its own. `utter status` shows which one is in use.

## Engines

| engine | what it is | speed (warm, Apple M5) | accuracy |
|---|---|---|---|
| `parakeet` (default) | NVIDIA Parakeet TDT v3 through Core ML (FluidAudio), on device | about 50 ms per pass | good; dictionary words bias the decoder; best for live dictation |
| `phonon` | Phonon-2 (a Parakeet TDT v3 derivative) on the Neural Engine, on device | fastest: about 10 ms for a few seconds of speech | lowest of the local engines; no vocabulary hints; with live dictation it can drop stretches of speech, so use it with `live.enabled false` |
| `whisper` | whisper.cpp large-v3-turbo with Metal, on device | about 0.5 s | most accurate; dictionary words go in as a prompt |
| `openai` | any OpenAI-compatible `/audio/transcriptions` endpoint | your server's | your model's; opt-in, audio leaves the Mac only when you pick this engine |

Phonon and Parakeet download their models on first use (about 345 and 460 MB); Whisper's (1.6 GB)
comes with `utter engine download whisper` or the Download button in Settings. The first launch
also compiles Phonon-2 for the Neural Engine, which takes about three minutes once; until it is
done, Parakeet (when installed) takes the dictations Phonon can't yet, and the menu says
`compiling 1/3, using parakeet`.

```sh
utter engine list
utter engine prepare phonon     # load (on first run: compile) now, and time each step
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
"$(brew --prefix postgresql@18)/bin/pg_restore" --clean --if-exists \
  -h ~/Library/Application\ Support/Utter/Postgres -d utter ~/Backups/utter.dump
```

Prefer your own Postgres server? `utter config set history.databaseURL postgres://localhost:5432/utter`
(Utter creates the database); set it back to `""` for Utter's own.

Restore with the `pg_restore` from the same PostgreSQL as the server: an older one first on your
`PATH` can't read the dump.

## Configuration

Settings live in `~/.config/utter/config.json` (edit it by hand, from the Settings window, or with
`utter config set`). The app reloads it on save. Unknown keys are rejected with a message that
says which one. `utter config list` shows every key.

| key | default | what it does |
|---|---|---|
| `live.enabled` | `true` | Transcribe while recording. |
| `live.typing` | `true` | Type settled words into the focused app as you talk. |
| `live.preview` | `true` | Show the words so far in the recording pill. |
| `live.intervalMs` | `250` | How often to re-transcribe while recording (50-5000). |
| `history.databaseURL` | `""` | Empty: Utter's own Postgres. Or a server, `postgres://user@host:5432/utter`. |
| `audio.inputDevice` | `""` | Microphone name or UID; empty follows the system default (`utter mic use`). |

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

The Phonon-2 model weights (downloaded on first use, not in this repository) are
[Phonon-2-CoreML](https://huggingface.co/FermionResearch/Phonon-2-CoreML) by Fermion Research,
derived from NVIDIA's Parakeet TDT 0.6B v3, under
[CC-BY-4.0](https://creativecommons.org/licenses/by/4.0/).

Original code is licensed under [Apache-2.0](LICENSE). See [NOTICE](NOTICE) and
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for third-party code (Parrot, whisper.cpp,
FluidAudio, phonon-coreml, SCOWL) and its licenses.

## Contributing

See [CONTRIBUTING](https://github.com/Exowatt-Labs/.github/blob/main/CONTRIBUTING.md). Contributions
require DCO sign-off (`git commit -s`); no CLA is required.

## Security

Please report vulnerabilities privately using [GitHub private vulnerability reporting](https://github.com/Exowatt-Labs/utter/security/advisories/new).
See the [security policy](https://github.com/Exowatt-Labs/.github/blob/main/SECURITY.md); do not open
a public issue.
