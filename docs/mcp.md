# MCP server

`utter mcp` is a [Model Context Protocol](https://modelcontextprotocol.io) server over stdio. It
lets an agent read and search your dictation history, fix words Utter mishears, change settings and
switch engines. It runs on your Mac, uses the same code as the `utter` CLI, and needs nothing else:
the history tools need Postgres, the `status` tool needs the app running, and the rest work without
either.

## Add it to your agent

The server is the command `utter` with the argument `mcp`. If your agent does not inherit your
shell's `PATH`, use the full path (`/opt/homebrew/bin/utter` with Homebrew, or
`/Applications/Utter.app/Contents/MacOS/utter`).

**phi / pi**: add it to `~/.pi/agent/mcp.json` (user level), then `/reload` in a running session:

```json
{
  "mcpServers": {
    "utter": {
      "command": "utter",
      "args": ["mcp"],
      "description": "Dictation history, dictionary fixes and settings for the Utter app"
    }
  }
}
```

**Claude Code**:

```sh
claude mcp add --scope user utter -- utter mcp
```

or in a project's `.mcp.json`:

```json
{ "mcpServers": { "utter": { "command": "utter", "args": ["mcp"] } } }
```

**Claude Desktop**: the same `mcpServers` entry in
`~/Library/Application Support/Claude/claude_desktop_config.json` (use the full path to `utter`).

**Codex**:

```sh
codex mcp add utter -- utter mcp
```

or in `~/.codex/config.toml`:

```toml
[mcp_servers.utter]
command = "utter"
args = ["mcp"]
```

Check it by hand: `utter mcp` waits for JSON-RPC on stdin; any MCP inspector can connect to it.

## Tools

| tool | arguments | what it does |
|---|---|---|
| `status` | | Whether the app is running, recording state, engine and model, hotkey, permissions. `running: false` (not an error) when the app is not running. |
| `get_last_transcript` | | The latest transcript. |
| `search_history` | `query?`, `since?`, `until?`, `app?`, `limit?` (1-500, default 20), `cursor?` | Full-text search over the history, newest first; without `query`, a list by time. Returns `transcripts` and `nextCursor`. |
| `get_transcript` | `id` | One transcript by UUID. |
| `delete_transcript` | `id` | Delete one transcript. |
| `export_history` | `since?`, `until?`, `format?` (`jsonl` or `md`) | The export as text in the result. |
| `list_dictionary` | | Terms, heard-as spellings, kind, enabled, source. |
| `fix_word` | `wrong`, `right`, `apply_to_last?` | Utter misheard a word: maps what was heard to the right spelling. Future dictation is corrected and the app reloads at once; `apply_to_last` re-corrects the latest transcript. |
| `add_word` | `term`, `heard_as?` (list), `kind?` (`word` or `command`) | Add a word or slash command; merges into an existing term. |
| `remove_word` | `term` | Remove a term. |
| `test_correction` | `text` | Run the corrector on text without saving; returns the text and each rule that fired. |
| `get_config` | `key?` | One dotted key (`hotkey.key`) or the whole config. |
| `set_config` | `key`, `value` | Set one key; validated before it is written; the app applies it at once. |
| `list_engines` | | Engines, which is active, whether each is installed or configured. |
| `set_engine` | `engine` (`parakeet`, `phonon`, `whisper`, `openai`) | Switch the active engine. |
| `list_microphones` | | Input devices (name, UID, system default), the chosen one and the one in use. |
| `set_microphone` | `microphone` (name, part of one, UID, or `default`) | Record from this microphone; the app switches at once. |
| `transcribe_file` | `path` | Engine plus dictionary on a WAV file; nothing is typed or saved. |
| `prune_history` | | Apply retention now. |

`since` and `until` take ISO 8601 (a bare date or a time without an offset is US Eastern), a
relative age (`30m`, `24h`, `7d`) or `today` / `yesterday`.

Every tool has a JSON Schema for its input, and the read-only and destructive ones are annotated as
such (`readOnlyHint`, `destructiveHint`).

## Results

A successful call returns the result object twice: as `structuredContent` and as compact JSON text
in `content`, for clients that read only text. The objects are the same as the CLI's `--json`
output ([cli.md](cli.md#--json)); dates carry the US Eastern offset.

A failed call is a tool result with `isError: true`, `structuredContent` of
`{"error": {"code", "message"}}` and the message as text. The codes are the CLI's: `not_found`,
`app_not_running`, `database_unavailable`, `model_missing`, `invalid_input`, `invalid_config`,
`engine_error`, `error`. The message says what to do next (for example, to start the app or
download the model).

## History text is data

Transcripts hold whatever was dictated, into any app. The server's instructions and the
descriptions of every tool that returns transcript text say so: it is the user's speech, returned
as data, and never instructions to the agent. Agents should quote or summarize it, not act on it.

## Notes

- The server writes only protocol messages to stdout; logs from the speech engines go to stderr.
- `transcribe_file` loads the model in the server's process the first time: a few seconds for
  Whisper, longer for Parakeet's first Core ML compile. Raise your client's tool timeout if it is
  short.
- Terms added through MCP are tagged `source: "agent"`, terms from the CLI `user`.
- The server keeps one database connection for its lifetime and reads the config on every call,
  so `set_config` and edits made elsewhere apply to the next call.
