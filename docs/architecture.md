# Architecture

Utter is one Swift package with three products that share a core library.

```
            ┌──────────────┐   control.sock (JSON lines)   ┌──────────────┐
 hotkey ──▶ │  UtterApp    │ ◀──────────────────────────── │  utter CLI   │ ◀── agents (utter mcp, stdio)
 mic    ──▶ │  (menu bar)  │                               │  + MCP       │
            └──────┬───────┘                               └──────┬───────┘
                   │              UtterCore (no AppKit)           │
                   ▼                                              ▼
   Config ─ Paths ─ Dictionary ─ Engines ─ Pipeline ─ Store ─ Control ─ Cleanup
                                   │                    │
                       Phonon / Parakeet /          Postgres `utter`
                       whisper.cpp / OpenAI-compat. (spool.jsonl when down)
```

## Targets

| target | what it is |
|---|---|
| `UtterCore` | Everything the app, CLI and MCP server share. No AppKit, so the CLI stays small. |
| `UtterApp` | The menu-bar app: hotkey, capture, recording pill, text insertion, settings, history, onboarding, control socket server. SwiftPM product `UtterApp`, shipped as `Utter.app/Contents/MacOS/UtterApp` (the names `Utter` and `utter` collide on case-insensitive volumes). |
| `utter` | The CLI (swift-argument-parser) and `utter mcp` (MCP over stdio). |
| `CWhisper` | whisper.cpp + ggml built as static libraries with Metal and Accelerate. |

## A dictation, end to end

1. `HotkeyMonitor` sees the key go down and `AudioCapture` (already warm) starts buffering.
2. With `live.enabled` (the default), `DictationPipeline.live` makes a `LiveTranscriber` over the
   growing capture buffer, with the active engine, the dictionary hints and the `Corrector`.
3. Every `live.intervalMs` with at least 150 ms of new audio, one pass transcribes the uncommitted
   audio. Words two passes in a row agree on are committed (LocalAgreement-2), corrected and handed
   to `LiveTyper`, which types them into the focused app as keystrokes; the pill shows the rest.
4. Key-up: one last pass over the tail (none when the last pass already heard a pause and nothing
   was said since), the rest is typed with a trailing space, then the `Transcript` is written to
   Postgres (`TranscriptStore`), or the spool when the database is down, off the typing path.
5. With live dictation off, the samples become an `AudioBuffer16k` at key-up and
   `DictationPipeline.process` runs engine, corrector and optional `LLMCleanup`, keeps the
   transcript, and `TextInserter` pastes it.
6. The spool drains into Postgres on reconnect; `Retention` prunes by age and size.

## Live dictation

`LiveTranscriber` (UtterCore, no AppKit) is engine-agnostic. Committed text is final: it is typed
at once and never retracted.

- **Passes.** One at a time; a slow engine just runs them back to back. Each pass covers the
  audio after the *cut* (the end of the last committed word) plus up to 3 s of committed audio as
  context, starting in a pause (an engine started mid-word invents words), so a pass stays a few
  seconds long however long the dictation.
- **Committing.** The words after the cut are found by aligning the pass's letters with the
  committed tail (timings drift between passes; letters also match a word heard joined or split).
  Words in quiet audio are dropped (models invent words in silence), the last 0.5 s waits for the
  next pass, and the last word waits unless the audio ends in a pause. A pass that skipped speech
  right after the cut commits nothing, and an empty decode of audio with speech is no news.
- **Dictionary.** The corrector runs on the joined uncommitted words. A piece is committed only
  where correcting it alone gives the same words as correcting it with what follows, and never
  ends on "slash"/"forward" or on the start of a dictionary term, so slash commands and aliases
  heard across passes are still fixed.
- **Engines.** `TimedSTTEngine` engines (phonon, parakeet) give word timings, which place the cut.
  Parakeet drops its decoder's babble on cut-off audio (words whose first piece scored under 5%,
  except dictionary terms). Engines without timings (whisper, openai) transcribe from the cut;
  past 10 s they cut at the last pause by energy and commit everything before it.
- **Key-up.** If the last pass ended in a pause and the audio since is quiet, its words are
  final with no engine call; otherwise one pass over the tail. `LiveTyper` (UtterApp) types pieces
  with `CGEventKeyboardSetUnicodeString` (at most 20 UTF-16 units per event, never splitting a
  character), keeps spacing and sentence capitalization across pieces, never types while secure
  input is on, and on Esc deletes what it typed with backspaces only if the same app and field
  still have focus.
- **Warm engines.** The active engine loads at launch, after a config change that touches it, and
  after `reload`; every few minutes of idle a silent pass keeps its model resident (macOS pages
  out a model nobody touched for hours, and the next dictation then pays seconds to page it in).

`Tests/UtterCoreTests/LiveHarnessTests.swift` runs a real engine over joined clips in real time
(`UTTER_LIVE_MANIFEST`) and reports time to first word, commit cadence, key-up-to-text latency
and WER against a one-shot pass.

## Files on disk

| path | contents |
|---|---|
| `~/.config/utter/config.json` | Settings. Validated on load; unknown keys are errors. The app watches it and reloads. |
| `~/Library/Application Support/Utter/Models/` | Model files. |
| `~/Library/Application Support/Utter/dictionary.json` | Mirror of the dictionary table. |
| `~/Library/Application Support/Utter/Postgres/` | Utter's own Postgres when `history.databaseURL` is empty: `data/` (the cluster), the Unix socket (mode 0700, no TCP) and `server.log`. The app starts it at launch and stops it when it quits; the CLI starts it when it needs it. |
| `~/Library/Application Support/Utter/spool.jsonl` | Transcripts waiting for Postgres (0600). |
| `~/Library/Application Support/Utter/control.sock` | The app's control socket (0600). |

Directories are created 0700. `UTTER_HOME=/dir` moves config to `/dir/config` and the rest to
`/dir/support`, which tests and a second instance use.

## Config

`Config` is a plain Codable struct whose defaults are the documented defaults. Loading checks the
file as a JSON tree against the defaults' tree (unknown key, wrong type, value not in the allowed
set), fills missing keys from the defaults, decodes, then runs `validate()`, and reports every
problem at once with the key's dot path. The same machinery gives dot-path access for the CLI and
MCP (`config.value(at: "hotkey.key")`, `config.set("hotkey.holdThresholdMs", "500")`).
`ConfigStore.save` validates and writes atomically (temp file + rename, 0600). `ConfigWatcher`
watches both the directory and the file so it keeps working across rename-based saves.

## Control socket

One JSON object per line, one request per connection:

```
→ {"cmd":"status"}                 ← {"ok":true,"status":{"state":"idle","engine":"whisper",...}}
→ {"cmd":"insert_test","text":"x"} ← {"ok":true}
→ {"cmd":"dictate_file","path":"/a.wav"} ← {"ok":true,"transcript":{...}}
→ {"cmd":"bogus"}                  ← {"ok":false,"error":"..."}
```

Commands: `status`, `start`, `stop`, `toggle`, `cancel`, `reload`, `insert_test`, `dictate_file`.
`dictate_file` runs the whole pipeline on a WAV file and inserts the result, which makes it the
end-to-end test path without a microphone. `ControlClient` reports "Utter is not running" when
nothing listens on the socket.

## JSON and time

Everything Utter writes as JSON uses `UtterJSON` (sorted keys, ISO 8601 UTC with milliseconds;
`history export` writes the same instants with the US Eastern offset).
`Transcript` and `DictionaryTerm` keep their dates on the millisecond grid so they round-trip
exactly through JSON and Postgres. User-facing times are shown in US Eastern.

## Tests

`swift test` uses swift-testing (`import Testing`); XCTest is not available with the Command Line
Tools alone. Store tests need a local Postgres and skip without one.
