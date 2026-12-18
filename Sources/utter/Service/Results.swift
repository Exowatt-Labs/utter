import Foundation
import UtterCore

// Result shapes shared by `--json` and the MCP tools. These are the stable machine-readable
// contract documented in docs/cli.md: add fields, never rename or remove them.

struct StatusResult: Codable, Sendable {
  var running: Bool
  var status: AppStatus?
  /// Set when the app is not running: how to start it.
  var hint: String?
}

struct ControlResult: Codable, Sendable {
  var command: String
  var ok: Bool
  var status: AppStatus?
  var message: String?
}

struct DictateResult: Codable, Sendable {
  var path: String
  var transcript: Transcript?
  var message: String?
}

struct TranscriptPage: Codable, Sendable {
  var transcripts: [Transcript]
  var nextCursor: String?
}

struct TranscriptResult: Codable, Sendable {
  var transcript: Transcript
}

struct DeleteResult: Codable, Sendable {
  var id: UUID
  var deleted: Bool
}

struct ExportResult: Codable, Sendable {
  var format: String
  var since: Date?
  var until: Date?
  var text: String
}

struct DictionaryList: Codable, Sendable {
  var terms: [DictionaryTerm]
  /// `database`, or `mirror` when Postgres was unreachable and the JSON mirror was read.
  var source: String
}

struct TermResult: Codable, Sendable {
  var term: DictionaryTerm
  /// False when the app was not running; it reads the dictionary at launch anyway.
  var appReloaded: Bool
}

struct FixResult: Codable, Sendable {
  var wrong: String
  var right: String
  var term: DictionaryTerm
  /// The latest transcript after re-correction, when `--last` / `apply_to_last` was set.
  var lastTranscript: Transcript?
  var appReloaded: Bool
}

struct RemoveResult: Codable, Sendable {
  var term: String
  var removed: Bool
  var appReloaded: Bool
}

struct ImportResult: Codable, Sendable {
  var imported: Int
  var terms: [DictionaryTerm]
  var appReloaded: Bool
}

struct CorrectionResult: Codable, Sendable {
  var input: String
  var text: String
  var changed: Bool
  var corrections: [Correction]
  var dictionaryEnabled: Bool
  var terms: Int
}

struct ConfigEntry: Codable, Sendable {
  var key: String?
  var value: ConfigValue
}

struct MicrophoneList: Codable, Sendable {
  /// `audio.inputDevice`: "" for the system default, else a name or UID.
  var chosen: String
  /// The microphone dictation records from now.
  var using: String?
  /// The chosen one is not connected, so the default is used.
  var chosenMissing: Bool
  var microphones: [AudioInput]
}

struct MicrophoneChange: Codable, Sendable {
  var chosen: String
  var previous: String
  var using: String?
  var appReloaded: Bool
}

struct ConfigChange: Codable, Sendable {
  var key: String
  var previous: ConfigValue
  var value: ConfigValue
  var path: String
  var appReloaded: Bool
}

struct ConfigList: Codable, Sendable {
  var path: String
  var exists: Bool
  var values: [String: ConfigValue]
}

struct ConfigPath: Codable, Sendable {
  var path: String
  var exists: Bool
}

struct EngineList: Codable, Sendable {
  var active: String
  var engines: [EngineRegistry.Info]
}

struct EngineChange: Codable, Sendable {
  var active: String
  var previous: String
  var installed: Bool
  var appReloaded: Bool
}

struct EngineDownload: Codable, Sendable {
  var engine: String
  var model: String
  var path: String?
  var message: String
}

struct EnginePrepare: Codable, Sendable {
  var engine: String
  var model: String
  var ready: Bool
  var ms: Int
  /// Phonon: each step of the load (the package, then each encoder function).
  var steps: [EngineStep]?
}

struct TranscribeResult: Codable, Sendable {
  var path: String
  var engine: String
  var model: String
  var rawText: String
  var finalText: String
  var corrections: [Correction]
  var audioMs: Int
  /// Engine time only (model load excluded).
  var latencyMs: Int
}

struct DatabaseStatus: Codable, Sendable {
  /// history.enabled: whether the app keeps transcripts at all.
  var enabled: Bool
  /// reachable, error, database (no password), databaseBytes, rowCount, oldest, newest,
  /// schemaVersion, spoolLines.
  var status: HistoryService.Status
}

struct PruneResult: Codable, Sendable {
  var retentionDays: Int
  var maxBytes: Int64
  var deletedRows: Int
  var deletedByAge: Int
  var deletedBySize: Int
  var databaseBytes: Int64
  var vacuumed: Bool
}

struct BackupResult: Codable, Sendable {
  var path: String
  var bytes: Int64
  /// The command that restores it (the pg_restore matching the pg_dump used).
  var restore: String
}

struct MigrateResult: Codable, Sendable {
  var database: String
  var schemaVersion: Int
  /// Migrations this run applied (empty when already current).
  var applied: [Int]
}

struct VersionResult: Codable, Sendable {
  var version: String
}
