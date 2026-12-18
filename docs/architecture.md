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
2. Key up (or the second tap): the samples become an `AudioBuffer16k`.
3. `DictationPipeline` builds `PromptHints` from the dictionary (`PromptBuilder`), asks the active
   `STTEngine` for text, runs the `Corrector`, and optionally `LLMCleanup`.
4. The `Transcript` is written to Postgres (`TranscriptStore`), or appended to the spool when the
   database is down, **before** `TextInserter` pastes it at the cursor.
5. The spool drains into Postgres on reconnect; `Retention` prunes by age and size.

## Engines

`EngineRegistry` builds the engine named by `engine.active` and keeps it loaded. `phonon`
(the default) is Phonon-2 on the Neural Engine through phonon-coreml: about 10 ms for a few
seconds of speech, with word timings (`TimedSTTEngine`), and no decode-time vocabulary. Its
encoder has 5, 10 and 15 s functions; longer audio is cut into windows at pauses. The first load
of each function in a program compiles it for the Neural Engine (about a minute each; under a
second afterwards), so the app loads the 5 s function first and the others after it. Until Phonon
is ready, each clip goes to whichever is able first: Phonon, once a loaded function holds the
clip, or `parakeet`, when that model is installed and loaded (Parakeet compiles on the Neural
Engine too on a first launch). The transcript records the engine that ran, and the status reads
`compiling 2/3, using parakeet`.

## Files on disk

| path | contents |
|---|---|
| `~/.config/utter/config.json` | Settings. Validated on load; unknown keys are errors. The app watches it and reloads. |
| `~/Library/Application Support/Utter/Models/` | Model files. |
| `~/Library/Application Support/Utter/dictionary.json` | Mirror of the dictionary table. |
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
