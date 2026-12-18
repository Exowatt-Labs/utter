# Dictionary

The dictionary is the list of words Utter should get right: product names, people's names, jargon
and slash commands. It works in two places:

1. **Before decoding**, `PromptBuilder` shows the engine the spellings (Whisper's initial prompt,
   Parakeet's vocabulary, the OpenAI `prompt` field).
2. **After decoding**, `Corrector` fixes what the engine still got wrong.

Code: `Sources/UtterCore/Dictionary/`. Terms live in Postgres (`dictionary_terms`) and in a JSON
mirror, `~/Library/Application Support/Utter/dictionary.json`.

## Terms

A `DictionaryTerm` has a `canonical` spelling, a list of `heardAs` phrases (what the engine writes
instead), a `kind` and an `enabled` flag.

| kind | canonical | what it does |
|---|---|---|
| `word` | `Kubernetes`, `Mac mini` | Written this way. Its heard-as phrases are replaced word for word; a single-word term is also matched by sound. |
| `command` | `/deploy-app` (the slash is optional; `skill:name` works too) | Written as `/deploy-app` when you say "slash deploy app". Its heard-as phrases also work after "slash", and are replaced on their own too. |

`utter dict fix <wrong> <right>` adds `wrong` to the heard-as list of `right` (creating `right` if
needed). That is the main way the dictionary grows: when Utter writes something wrong, tell it once.

## The corrector

A port of the dictionary corrector in phi remote (Exowatt, Apache-2.0). Three passes, all
conservative:

1. **Spoken slash commands.** "slash X", "forward slash X" (also heard as "for slash", "for sash")
   and "/X" become `/command` when X sounds like a known command: "forward slash deploy app" ->
   `/deploy-app`, "slash build v two" -> `/build-v2`. Anything else after "slash" stays as heard
   ("his slash her").
2. **Heard-as phrases**, matched word for word, ignoring case and punctuation, never across a
   comma or a line break: "cooper netties" -> Kubernetes.
3. **Near misses by sound.** One to three words that sound like one of your single-word terms
   become it ("XLine" -> Exaline, "arcodine" -> Arcodyne, "X A tree" -> ExaTree). A sound key
   (consonant skeleton, voiced and voiceless pairs merged) must match, or be one sound off, and the
   respelling must be close (short words must sound identical). A common English word is never
   changed this way: about 70,000 words from SCOWL (size 50, with capitalized words and first
   names, see `THIRD_PARTY_NOTICES.md`) plus everyday tech words. Words are joined only from one
   that is not common. Words cased on purpose ("iMessage") are left alone.

Case and punctuation around a corrected word are kept, possessives too ("exalean's" -> "Exaline's").

After the port, one more step of Utter's own (`Casing.swift`) puts a term's capitalization back when
the engine wrote the right word in the wrong case ("novadb" -> NovaDB, "/Deploy-App" ->
`/deploy-app`, "night owl" -> Night Owl), and joins a term the engine split with a hyphen or a dot
("zor-blex" -> Zorblex). It only does this for terms whose spelling says the case
matters: capitals inside the word or phrase, all caps (unless the word is everyday English, so a
term `IT` never changes "it"), slash commands, and words that are not common English. A term that
is a common word ("Comet") leaves "the comet" alone.

Each change is reported as a `Correction` (`alias`, `phonetic`, `command` or `casing`) and stored
with the transcript. `dictionary.phonetic: false` in the config turns pass 3 off.

Build a `Corrector` once per dictionary change, not per dictation: it compiles lookup tables.

## Prompt hints

`PromptBuilder.hints(for:maxTerms:)` takes the enabled terms, most recently changed first (a fix
bumps `updatedAt`), at most `maxTerms` (`engine.whisper.promptMaxTerms`, 60 by default). Commands are
written as `/name`. `terms` is the list; `text` is the Whisper initial prompt, the spellings joined
by commas and ending in a period, cut at 500 characters (Whisper keeps only the last 224 prompt
tokens).

## The mirror file

`DictionaryMirror` reads and writes `dictionary.json`: a JSON array of terms sorted by canonical
spelling (UtterJSON dates). Writes go to a temporary file that is renamed over the old one, mode
0600, so the app's file watcher never reads half a file. The app reads the mirror first, so the
dictionary works while Postgres is down.

## Tests

`swift test --filter Dictionary` runs the ported tests on a made-up vocabulary
(`Tests/UtterCoreTests/DictionaryFixtures.swift`): a corpus of real-shaped dictation, every
correction rule, prompt hints and the mirror file.

`DictionaryParityTests` compares the Swift port with the TypeScript original on the original's own
fixtures, corpus and test cases. Those hold a private vocabulary, so they are not in this
repository: export them as JSON (the shape is at the top of the test file) and run
`UTTER_PARITY_FIXTURE=/path/to/parity.json swift test --filter DictionaryParity`. Without the
variable the suite is skipped.
