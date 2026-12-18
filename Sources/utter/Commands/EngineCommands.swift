import ArgumentParser
import Foundation
import UtterCore

struct EngineCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "engine",
    abstract: "Speech engines: phonon (local, fastest, default), parakeet (local), whisper (local, most accurate), openai (your server, opt-in).",
    subcommands: [EngineListCommand.self, EngineUse.self, EngineDownloadCommand.self, EnginePrepareCommand.self])
}

struct EngineListCommand: UtterCommand {
  static let configuration = CommandConfiguration(commandName: "list", abstract: "List engines and whether each is ready.")
  @OptionGroup var output: OutputOptions

  func execute() async throws {
    let r = try await UtterService(source: "user").engines()
    try Out.emit(r, json: output.json) {
      r.engines.map { e in
        "\(e.active ? "*" : " ") \(Fmt.pad(e.id, 9)) \(Fmt.pad(e.model.isEmpty ? "-" : e.model, 22)) \(e.status)\(e.remote ? " (sends audio to your server)" : "")"
      }.joined(separator: "\n")
    }
  }
}

struct EngineUse: UtterCommand {
  static let configuration = CommandConfiguration(commandName: "use", abstract: "Switch the active engine.")
  @OptionGroup var output: OutputOptions
  @Argument(help: "phonon, parakeet, whisper or openai.") var engine: String

  func execute() async throws {
    let r = try await UtterService(source: "user").setEngine(engine)
    try Out.emit(r, json: output.json) {
      var s = "engine: \(r.active) (was \(r.previous))"
      if !r.installed, r.active != "openai" { s += "\nits model is not downloaded yet: run `utter engine download`" }
      return s
    }
  }
}

struct EngineDownloadCommand: UtterCommand {
  static let configuration = CommandConfiguration(
    commandName: "download", abstract: "Download the engine's model (default: the active engine).")
  @OptionGroup var output: OutputOptions
  @Argument(help: "phonon, parakeet or whisper (default: active).") var engine: String?
  @Option(help: "Install from a local copy instead: the Phonon-2-CoreML folder or the whisper .bin file (sha256 checked), or the parakeet model folder.") var from: String?

  func execute() async throws {
    defer { ProgressLine.clear(json: output.json) }
    let r = try await UtterService(source: "user").download(engine: engine, from: from, progress: ProgressLine.handler(json: output.json))
    ProgressLine.clear(json: output.json)
    try Out.emit(r, json: output.json) { r.path.map { "\(r.message)\n\($0)" } ?? r.message }
  }
}

struct EnginePrepareCommand: UtterCommand {
  static let configuration = CommandConfiguration(
    commandName: "prepare", abstract: "Load the engine's model once here to check it works, and time each step.")
  @OptionGroup var output: OutputOptions
  @Argument(help: "phonon, parakeet, whisper or openai (default: active).") var engine: String?

  func execute() async throws {
    let progress = ProgressLine.handler(json: output.json)
    let r = try await withService { try await $0.prepare(engine: engine, progress: progress) }
    ProgressLine.clear(json: output.json)
    try Out.emit(r, json: output.json) {
      var lines = ["\(r.engine) \(r.model) ready in \(r.ms) ms"]
      for s in r.steps ?? [] { lines.append("  \(Fmt.pad(s.step, 16)) \(s.ms) ms") }
      return lines.joined(separator: "\n")
    }
  }
}

struct Transcribe: UtterCommand {
  static let configuration = CommandConfiguration(
    abstract: "Transcribe a WAV file on this Mac with the engine and dictionary (nothing is inserted or saved).")
  @OptionGroup var output: OutputOptions
  @Argument(help: "Audio file (WAV; any rate, converted to 16 kHz mono).") var wav: String
  @Option(help: "phonon, parakeet, whisper or openai (default: active).") var engine: String?

  func execute() async throws {
    let progress = ProgressLine.handler(json: output.json)
    let r = try await withService { try await $0.transcribe(path: wav, engine: engine, progress: progress) }
    ProgressLine.clear(json: output.json)
    try Out.emit(r, json: output.json) {
      var lines = [r.finalText]
      if !r.corrections.isEmpty {
        lines.append("")
        lines.append("heard: \(r.rawText)")
        lines.append(Human.corrections(r.corrections))
      }
      return lines.joined(separator: "\n")
    }
    if !output.json {
      Out.err("\(r.engine) \(r.model): \(r.audioMs) ms of audio in \(r.latencyMs) ms")
    }
  }
}

struct DB: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "db", abstract: "The history database (local Postgres).",
    subcommands: [DBStatus.self, DBPrune.self, DBBackup.self, DBMigrate.self])
}

struct DBStatus: UtterCommand {
  static let configuration = CommandConfiguration(commandName: "status", abstract: "Check the database (exit 4 when unreachable).")
  @OptionGroup var output: OutputOptions

  func execute() async throws {
    let r = await withServiceNoThrow { await $0.dbStatus() }
    let s = r.status
    try Out.emit(r, json: output.json) {
      var lines = ["\(s.database): \(s.reachable ? "ready" : "unreachable")"]
      if let e = s.error { lines.append(e) }
      if s.reachable {
        var line = "\(Fmt.count(s.rowCount ?? 0, "transcript")), \(Fmt.bytes(s.databaseBytes ?? 0)), schema v\(s.schemaVersion ?? 0)"
        if let oldest = s.oldest, let newest = s.newest { line += ", \(Eastern.short(oldest)) to \(Eastern.short(newest))" }
        lines.append(line)
      }
      if !r.enabled { lines.append("history is off (history.enabled = false)") }
      if s.spoolLines > 0 { lines.append("\(Fmt.count(s.spoolLines, "transcript")) waiting in the spool") }
      return lines.joined(separator: "\n")
    }
    if !s.reachable { throw ExitCode(CLIError(.databaseUnavailable, "").exitCode) }
  }
}

struct DBPrune: UtterCommand {
  static let configuration = CommandConfiguration(
    commandName: "prune", abstract: "Apply retention now (history.retentionDays, history.maxBytes).")
  @OptionGroup var output: OutputOptions

  func execute() async throws {
    let r = try await withService { try await $0.prune() }
    try Out.emit(r, json: output.json) {
      "deleted \(Fmt.count(r.deletedRows, "transcript")); database is \(Fmt.bytes(r.databaseBytes))\(r.vacuumed ? " (vacuumed)" : "")"
    }
  }
}

struct DBBackup: UtterCommand {
  static let configuration = CommandConfiguration(commandName: "backup", abstract: "pg_dump -Fc the database.")
  @OptionGroup var output: OutputOptions
  @Argument(help: "Output file (default: a dated file in the current directory).") var path: String?

  func execute() async throws {
    let r = try await withService { try await $0.backup(to: path) }
    try Out.emit(r, json: output.json) { "wrote \(r.path) (\(Fmt.bytes(r.bytes)))\nrestore with: \(r.restore)" }
  }
}

struct DBMigrate: UtterCommand {
  static let configuration = CommandConfiguration(
    commandName: "migrate", abstract: "Create the database if needed and run migrations.")
  @OptionGroup var output: OutputOptions

  func execute() async throws {
    let r = try await withService { try await $0.migrate() }
    try Out.emit(r, json: output.json) {
      "\(r.database): schema v\(r.schemaVersion)" + (r.applied.isEmpty ? ", up to date" : ", applied \(r.applied.map(String.init).joined(separator: ", "))")
    }
  }
}

func withServiceNoThrow<T>(_ body: (UtterService) async -> T) async -> T {
  let service = UtterService(source: "user")
  let result = await body(service)
  await service.close()
  return result
}
