# utter CLI

`utter` controls the Utter app, searches your dictation history (the "voice clipboard"), fixes the
dictionary, edits the config, manages speech engines and runs the MCP server. The Homebrew cask
installs it next to the app (`Utter.app/Contents/MacOS/utter`).

Every command takes `--json`. Times are US Eastern.

```sh
utter status                           # what the app is doing
utter last | pbcopy                    # the latest transcript's text
utter history search "deploy plan" --since 7d
utter dict fix "cube control" kubectl --last
utter dict test "run cube control on staging"
utter config set hotkey.key ctrl+opt+space
utter transcribe clip.wav              # engine + dictionary on a file; nothing is typed or saved
utter doctor --fix
```

## Commands

### The app (control socket)

These talk to the running app over `~/Library/Application Support/Utter/control.sock`. When the
app is not running they exit 3 with `Utter app is not running — start it with open -a Utter`.

| command | what it does |
|---|---|
| `status` | State (idle, recording, transcribing), engine and model, hotkey, history database, macOS permissions. Exit 3 when the app is not running (`--json` still prints `{"running": false, "hint": ...}`). |
| `start` / `stop` / `toggle` / `cancel` | Same as the hotkey: start recording, stop (transcribe and type), toggle, or stop and discard. |
| `dictate <wav>` | The app runs the whole pipeline on a WAV file: transcribe, correct, save to history and type at the cursor. The end-to-end test without a microphone. |

### History

Transcripts live in local Postgres (database `utter`, see `history.databaseURL`). Commands that need
it try to start Homebrew Postgres once if it is down, and exit 4 if it is still unreachable.

| command | what it does |
|---|---|
| `last` | The latest transcript's final text (`--json`: the whole transcript). Falls back to the spool when Postgres is down. |
| `history list [--since] [--until] [--app] [--limit] [--cursor]` | Newest first. `--limit` 1-500 (default 20); when there are more, the output ends with the `--cursor` for the next page. |
| `history search <words> [same options]` | Full-text search (English stemming) over the final text. |
| `history get <id>` | One transcript: time, app, engine, what was heard, which fixes applied, the text. |
| `history delete <id>` | Delete one transcript for good. |
| `history export [--format jsonl\|md] [--since] [--until] [--output file]` | JSON lines (one transcript per line, times with the US Eastern offset) or Markdown grouped by day. Files are written 0600. |

`--since` and `--until` take `2026-12-17`, `2026-12-17T09:30`, a full ISO 8601 time with offset,
a relative age (`30m`, `24h`, `7d`, `2w`), or `today` / `yesterday`. Dates and times without an
offset are US Eastern. `--app` matches the app name or bundle id. Ids are the UUIDs that `history
list` prints.

### Dictionary

| command | what it does |
|---|---|
| `dict list` | Terms, their heard-as spellings and kind. Reads the JSON mirror when Postgres is down. |
| `dict add <term> [--heard-as text]... [--kind word\|command]` | Add a word, or a slash command (`/deploy`; the kind is inferred from the slash). Adding an existing term merges the heard-as spellings. |
| `dict fix <wrong> <right> [--last]` | Utter wrote `<wrong>`, you meant `<right>`: `<right>` becomes a term if it is new and `<wrong>` one of its heard-as spellings. Future dictation is corrected; the running app reloads at once. `--last` also re-corrects the latest transcript from its raw text (the raw text is kept). |
| `dict remove <term>` | Remove a term and its heard-as spellings. |
| `dict test <text>` | Run the corrector on some text and show which rules fired (alias, phonetic, command, casing). Saves nothing. |
| `dict import <file\|->` | Merge terms from JSON: `[{"canonical": "kubectl", "heardAs": ["cube control"], "kind": "word"}]`. `heardAs` and `kind` are optional. |
| `dict export [--output file]` | The same format, sorted. It is always JSON, with or without `--json`. |

The dictionary works at two points: its terms bias the speech engine (the Whisper prompt, the
Parakeet vocabulary, the OpenAI `prompt` field), then the corrector rewrites what was heard. See
[dictionary.md](dictionary.md).

### Config

`~/.config/utter/config.json` (or `$UTTER_HOME/config/config.json`). Keys are dotted:
`hotkey.key`, `hotkey.mode`, `engine.active`, `engine.whisper.model`, `history.retentionDays`,
`live.enabled`, `live.typing`, `live.preview`, `live.intervalMs`, ... Live dictation
(`live.*`, all on by default, 250 ms between passes) is described in the README.

| command | what it does |
|---|---|
| `config get [key]` | One value, a section (`engine.whisper`) or the whole config. |
| `config set <key> <value>` | The value is converted to the key's type (`30`, `true`, `on`). The whole config is validated before it is written, atomically; the app applies it at once. |
| `config list` | Every key and value. |
| `config path` | Where the file is. |
| `config edit` | Opens a copy in `$VISUAL` / `$EDITOR` (default `vi`) and saves it only if it is valid; at a terminal it offers to edit again. |

Unknown keys exit 2 with a "did you mean" hint; invalid values exit 65 and name the key. Hotkeys
are a modifier alone (`right_option`, `left_option`, `right_command`, `fn`, `right_control`,
`right_shift`) or a chord such as `ctrl+opt+space`; modes are `hold`, `toggle` and `hybrid`.

### Microphone

| command | what it does |
|---|---|
| `mic list` | Every input device, `*` on the one dictation records from, which is the system default, and what is chosen (`audio.inputDevice`). |
| `mic use <name\|uid\|default>` | Record from this microphone. Takes a connected device's name, part of one (`yeti`), or its UID, and saves the full name; `default` follows the system default input. Exit 2 when nothing connected matches. An unplugged choice falls back to the system default until it is back. |

### Engines

| command | what it does |
|---|---|
| `engine list` | `parakeet` (default; best for live dictation), `phonon` (fastest per pass, about 10 ms; drops words when streaming), `whisper` (most accurate) and `openai`, which is active, and whether each is installed (or, for `openai`, configured). |
| `engine use <id>` | Switch the active engine. `openai` needs `engine.openai.baseURL` and `engine.openai.model` first; it sends audio to that server. |
| `engine download [id] [--from path]` | Download the model, with progress on stderr. `--from` installs a copy you already have: the `Phonon-2-CoreML` folder (`hf download FermionResearch/Phonon-2-CoreML`) or the Whisper `.bin` file (sha256 checked), or the Parakeet model folder. |
| `engine prepare [id]` | Load the model once in this process to check it works, and print how long it took; for `phonon`, each step too. The first load of Phonon-2 in a program compiles it for the Neural Engine (about a minute for each of its 5, 10 and 15 s encoders); later loads take under a second. The app compiles its own copy at launch and meanwhile hands longer dictations to `parakeet` when that is installed. |
| `transcribe <wav> [--engine id]` | Engine plus corrector on a file, like dictation, but nothing is typed or saved and LLM cleanup is skipped. Prints the text; when the dictionary changed something, also what was heard and each fix. Timing goes to stderr. |

### Database

| command | what it does |
|---|---|
| `db status` | Reachable or not, size, number of transcripts, oldest and newest, schema version, spool lines. Never starts the server. Exit 4 when unreachable. |
| `db migrate` | Create the database if needed and run migrations. |
| `db prune` | Apply retention now: delete transcripts older than `history.retentionDays`, then the oldest until the database is under `history.maxBytes`. The app also prunes at launch and hourly. |
| `db backup [path]` | `pg_dump -Fc` to `path` (default: a dated file in the current directory), 0600. Prints the restore command, which uses the `pg_restore` from the same PostgreSQL as the `pg_dump`. |

### Doctor

`utter doctor` checks the config, whether the app is running, the control socket, the app's
Microphone, Accessibility and Input Monitoring permissions (as the app reports them: macOS grants
permissions per app, so the CLI's own would mean nothing), the database, the active engine's model
and the hotkey (including whether macOS has taken the Fn key). It exits 1 if a check failed.

`utter doctor --fix` also starts Homebrew Postgres if it is down, creates and migrates the database,
saves spooled transcripts and downloads the missing model. It never changes permissions: it tells
you which System Settings pane to open.

### Other

| command | what it does |
|---|---|
| `mcp` | The MCP server on stdio, for agents. See [mcp.md](mcp.md). |
| `version` | The version. |

## `--json`

With `--json` a command prints exactly one JSON object on stdout (pretty, sorted keys) and nothing
else; progress goes to stderr and only without `--json`. Fields are added over time, never renamed
or removed. Dates are ISO 8601 with the US Eastern offset, such as `2026-12-17T18:40:12-05:00`.

The shapes, by command:

| command | object |
|---|---|
| `status` | `{running, status?: {state, engine, model, engineReady, engineStatus?, hotkey, mode, database, spooled, version, pid, permissions?: {microphone, accessibility, inputMonitoring}}, hint?}` |
| `start` `stop` `toggle` `cancel` | `{command, ok, status?, message?}` |
| `dictate` | `{path, transcript?, message?}` |
| `last`, `history get` | `{transcript}` |
| `history list`, `history search` | `{transcripts: [...], nextCursor?}` |
| `history delete` | `{id, deleted}` |
| `history export` | `{format, since?, until?, text}` (with `-o`: `{format, path, bytes}`) |
| `dict list` | `{terms: [...], source: "database" \| "mirror"}` |
| `dict add` | `{term, appReloaded}` |
| `dict fix` | `{wrong, right, term, lastTranscript?, appReloaded}` |
| `dict remove` | `{term, removed, appReloaded}` |
| `dict test` | `{input, text, changed, corrections, dictionaryEnabled, terms}` |
| `dict import` | `{imported, terms, appReloaded}` |
| `dict export` | the term array itself (the import format) |
| `config get` | `{key?, value}` |
| `config set`, `config edit` | `{key, previous, value, path, appReloaded}` |
| `config list` | `{path, exists, values: {"hotkey.key": ..., ...}}` |
| `config path` | `{path, exists}` |
| `engine list` | `{active, engines: [{id, model, installed, active, remote, ready, status}]}` |
| `engine use` | `{active, previous, installed, appReloaded}` |
| `engine download` | `{engine, model, path?, message}` |
| `engine prepare` | `{engine, model, ready, ms, steps?: [{step, ms}]}` |
| `transcribe` | `{path, engine, model, rawText, finalText, corrections, audioMs, latencyMs}` |
| `db status` | `{enabled, status: {reachable, error?, database, databaseBytes?, rowCount?, oldest?, newest?, schemaVersion?, spoolLines}}` |
| `db prune` | `{retentionDays, maxBytes, deletedRows, deletedByAge, deletedBySize, databaseBytes, vacuumed}` |
| `db backup` | `{path, bytes, restore}` |
| `db migrate` | `{database, schemaVersion, applied}` |
| `doctor` | `{ok, checks: [{name, state: ok\|warn\|fail\|fixed\|skipped, detail, fix?}]}` |
| `version` | `{version}` |

A transcript is `{id, createdAt, rawText, finalText, corrections: [{from, to, kind}], engine,
model, audioMs, latencyMs, appBundleId?, appName?}`; a term is `{id, canonical, heardAs, kind,
enabled, source, createdAt, updatedAt}`.

Errors print `{"error": {"code": "...", "message": "..."}}` on stdout with `--json`, and
`utter: <message>` on stderr without it.

## Exit codes

| code | error code | meaning |
|---|---|---|
| 0 | | success |
| 1 | `error`, `engine_error` | anything else (also: `doctor` found a failure) |
| 2 | `not_found` | no such transcript, term, config key or file |
| 3 | `app_not_running` | the Utter app is not running |
| 4 | `database_unavailable` | Postgres is unreachable |
| 5 | `model_missing` | the engine's model is not downloaded |
| 64 | `invalid_input` | bad arguments |
| 65 | `invalid_config` | the config, or the change, is not valid |

## Environment

- `UTTER_HOME`: keep everything under one directory (config in `$UTTER_HOME/config`, the rest in
  `$UTTER_HOME/support`). For tests and a second instance.
- `VISUAL`, `EDITOR`: the editor for `config edit`.
- `UTTER_OPENAI_API_KEY`: the key for the `openai` engine (else `engine.openai.apiKeyFile`).
