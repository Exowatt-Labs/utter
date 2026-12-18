import Foundation
import UtterCore

/// Every operation behind the CLI commands and the MCP tools, so both behave the same.
/// `source` tags dictionary terms this process creates: `user` (CLI) or `agent` (MCP).
actor UtterService {
  let source: String
  /// Connected history (Postgres), kept for the life of the process (the MCP server reuses it).
  private var connected: HistoryService?
  private var connectedURL: String?

  init(source: String) {
    self.source = source
  }

  func close() async {
    await connected?.close()
    connected = nil
  }

  nonisolated func config() throws -> Config {
    try ConfigStore.load()
  }

  // MARK: - App (control socket)

  /// Sends one request; a refusal from the app becomes an error.
  nonisolated func control(_ request: ControlRequest, timeout: TimeInterval = 5) throws -> ControlResponse {
    let response = try ControlClient().send(request, timeout: timeout)
    guard response.ok else { throw CLIError(.failed, response.error ?? "Utter refused \(request.command)") }
    return response
  }

  /// Not running is a normal answer here, not an error.
  nonisolated func status() throws -> StatusResult {
    do {
      return StatusResult(running: true, status: try control(.status).status, hint: nil)
    } catch let e as ControlClient.ClientError {
      if case .appNotRunning = e { return StatusResult(running: false, status: nil, hint: CLIError.appNotRunningMessage) }
      throw e
    }
  }

  nonisolated func command(_ request: ControlRequest) throws -> ControlResult {
    let r = try control(request)
    return ControlResult(command: request.command, ok: r.ok, status: r.status, message: r.message)
  }

  nonisolated func dictate(path: String) throws -> DictateResult {
    let url = try existingFile(path)
    // The app runs the whole pipeline (model load included) before it answers.
    let r = try control(.dictateFile(path: url.path), timeout: 180)
    return DictateResult(path: url.path, transcript: r.transcript, message: r.message)
  }

  /// Tells the app to re-read config and dictionary. Best effort: the app also reads both at
  /// launch and watches the config file.
  nonisolated func pingReload() -> Bool {
    (try? ControlClient().send(.reload, timeout: 2).ok) ?? false
  }

  // MARK: - Database

  /// The history service, connected: creates the database and runs migrations if needed, starts
  /// Homebrew Postgres once if it is down, and drains the spool.
  func history() async throws -> HistoryService {
    let c = try config()
    if let connected, connectedURL == c.history.databaseURL { return connected }
    await close()
    let h = HistoryService(config: c)
    if case .unavailable(let why) = await h.start(startServer: true) {
      await h.close()
      throw CLIError(.databaseUnavailable, "Postgres is unavailable at \((try? DatabaseLocation(url: c.history.databaseURL))?.redacted ?? Redact.url(c.history.databaseURL)): \(why) (see `utter doctor`)")
    }
    connected = h
    connectedURL = c.history.databaseURL
    return h
  }

  func transcriptStore() async throws -> TranscriptStore { try await history().transcripts }
  func dictionaryStore() async throws -> DictionaryStore { try await history().dictionary }

  /// Reads only: connects without starting a server.
  func dbStatus() async -> DatabaseStatus {
    let c = (try? config()) ?? Config()
    let h = HistoryService(config: c)
    await h.start(startServer: false)
    let status = await h.status()
    await h.close()
    return DatabaseStatus(enabled: c.history.enabled, status: status)
  }

  func migrate() async throws -> MigrateResult {
    let h = try await history()
    let ran = try await h.db.migrate()
    return MigrateResult(database: h.db.location?.redacted ?? Redact.url(h.db.url), schemaVersion: try await h.db.schemaVersion(), applied: ran)
  }

  func prune() async throws -> PruneResult {
    let c = try config()
    let r = try await history().prune(maxAgeDays: c.history.retentionDays, maxBytes: c.history.maxBytes)
    return PruneResult(retentionDays: c.history.retentionDays, maxBytes: c.history.maxBytes,
                       deletedRows: r.deletedRows, deletedByAge: r.deletedByAge, deletedBySize: r.deletedBySize,
                       databaseBytes: r.databaseBytes, vacuumed: r.vacuumed)
  }

  func backup(to path: String?) async throws -> BackupResult {
    let c = try config()
    let target = path.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
    let url = try await Backup.run(databaseURL: c.history.databaseURL, to: target)
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    return BackupResult(path: url.path, bytes: size, restore: Backup.restoreCommand(databaseURL: c.history.databaseURL, dump: url))
  }

  // MARK: - History

  func last() async throws -> Transcript {
    do {
      if let t = try await transcriptStore().latest(limit: 1).first { return t }
    } catch {
      // Dictation spools while Postgres is down; the newest line is the latest transcript.
      let e = CLIError.wrap(error)
      guard e.code == .databaseUnavailable, let t = Self.lastSpooled() else { throw e }
      return t
    }
    throw CLIError(.notFound, "no transcripts yet: dictate something first")
  }

  func search(query: String?, since: String?, until: String?, app: String?, limit: Int?, cursor: String?) async throws -> TranscriptPage {
    let limit = limit ?? 20
    guard (1...500).contains(limit) else { throw CLIError(.invalidInput, "limit must be between 1 and 500") }
    // Check the arguments before touching the database.
    let s = try since.map { try TimeParser.parse($0) }
    let u = try until.map { try TimeParser.parse($0) }
    let page = try await transcriptStore().search(
      query: query.flatMap { $0.isEmpty ? nil : $0 }, since: s, until: u,
      app: app.flatMap { $0.isEmpty ? nil : $0 },
      limit: limit, cursor: cursor.flatMap { $0.isEmpty ? nil : $0 })
    return TranscriptPage(transcripts: page.items, nextCursor: page.nextCursor)
  }

  func get(id: String) async throws -> Transcript {
    let uuid = try Self.uuid(id)
    guard let t = try await transcriptStore().get(id: uuid) else { throw CLIError(.notFound, "no transcript with id \(id)") }
    return t
  }

  func delete(id: String) async throws -> DeleteResult {
    let uuid = try Self.uuid(id)
    guard try await transcriptStore().delete(id: uuid) else { throw CLIError(.notFound, "no transcript with id \(id)") }
    return DeleteResult(id: uuid, deleted: true)
  }

  func export(format: String?, since: String?, until: String?) async throws -> ExportResult {
    let name = (format ?? "jsonl").lowercased()
    guard let f = TranscriptStore.ExportFormat(rawValue: name) else {
      throw CLIError(.invalidInput, "format must be jsonl or md, got \(name)")
    }
    let s = try since.map { try TimeParser.parse($0) }
    let u = try until.map { try TimeParser.parse($0) }
    let text = try await transcriptStore().export(format: f, since: s, until: u)
    return ExportResult(format: f.rawValue, since: s, until: u, text: text)
  }

  // MARK: - Dictionary

  /// Terms from Postgres, or from the JSON mirror when Postgres is down (dictation does the same).
  func terms() async throws -> DictionaryList {
    do {
      return DictionaryList(terms: try await dictionaryStore().list(), source: "database")
    } catch {
      let e = CLIError.wrap(error)
      guard e.code == .databaseUnavailable, let mirror = Self.mirrorTerms() else { throw e }
      return DictionaryList(terms: mirror, source: "mirror")
    }
  }

  /// The store infers the kind (/name is a command), reuses an existing term case-insensitively
  /// and rewrites the mirror; the app is pinged to reload at once.
  func fix(wrong: String, right: String, applyToLast: Bool) async throws -> FixResult {
    let phonetic = try config().dictionary.phonetic
    let r = try await history().fix(wrong: wrong, right: right, applyToLast: applyToLast, phonetic: phonetic, source: source)
    return FixResult(wrong: wrong.trimmingCharacters(in: .whitespacesAndNewlines), right: r.term.canonical,
                     term: r.term, lastTranscript: r.transcript, appReloaded: pingReload())
  }

  func add(term: String, heardAs: [String], kind: String?) async throws -> TermResult {
    let canonical = term.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !canonical.isEmpty else { throw CLIError(.invalidInput, "the term is empty") }
    let kind = try kind.map(Self.parseKind) ?? Self.kind(for: canonical)
    let aliases = heardAs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && $0 != canonical }
    let store = try await dictionaryStore()
    var result: DictionaryTerm
    if var existing = try await store.find(canonical) {
      existing.kind = kind
      existing.enabled = true
      existing.heardAs = Self.merge(existing.heardAs, aliases)
      existing.updatedAt = Date()
      result = try await store.upsert(existing)
    } else {
      result = try await store.upsert(DictionaryTerm(canonical: canonical, heardAs: Self.merge([], aliases), kind: kind, source: source))
    }
    return TermResult(term: result, appReloaded: pingReload())
  }

  func remove(term: String) async throws -> RemoveResult {
    let canonical = term.trimmingCharacters(in: .whitespacesAndNewlines)
    guard try await dictionaryStore().remove(canonical: canonical) else {
      throw CLIError(.notFound, "no dictionary term '\(canonical)' (see `utter dict list`)")
    }
    return RemoveResult(term: canonical, removed: true, appReloaded: pingReload())
  }

  func test(text: String) async throws -> CorrectionResult {
    let c = try config()
    let list = try await terms()
    let (out, corrections) = Corrector(terms: list.terms, phonetic: c.dictionary.phonetic).correct(text)
    return CorrectionResult(input: text, text: out, changed: out != text, corrections: corrections,
                            dictionaryEnabled: c.dictionary.enabled, terms: list.terms.filter(\.enabled).count)
  }

  func importTerms(_ items: [PortableTerm]) async throws -> ImportResult {
    let store = try await dictionaryStore()
    var saved: [DictionaryTerm] = []
    for item in items {
      let canonical = item.canonical.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !canonical.isEmpty else { continue }
      let aliases = (item.heardAs ?? []).filter { !$0.isEmpty && $0 != canonical }
      let kind = item.kind ?? Self.kind(for: canonical)
      var term = try await store.find(canonical) ?? DictionaryTerm(canonical: canonical, kind: kind, source: "import")
      term.heardAs = Self.merge(term.heardAs, aliases)
      term.kind = kind
      term.enabled = true
      saved.append(try await store.upsert(term))
    }
    return ImportResult(imported: saved.count, terms: saved, appReloaded: pingReload())
  }

  func exportTerms() async throws -> [PortableTerm] {
    try await terms().terms
      .sorted { $0.canonical.localizedCaseInsensitiveCompare($1.canonical) == .orderedAscending }
      .map { PortableTerm(canonical: $0.canonical, heardAs: $0.heardAs, kind: $0.kind) }
  }

  // MARK: - Config

  nonisolated func getConfig(key: String?) throws -> ConfigEntry {
    let c = try config()
    guard let key, !key.isEmpty else { return ConfigEntry(key: nil, value: c.tree) }
    return ConfigEntry(key: key, value: try Self.value(c, key))
  }

  /// Validates the whole config before writing; the app's watcher applies it.
  nonisolated func setConfig(key: String, value: ConfigValue) throws -> ConfigChange {
    var c = try config()
    let previous = try Self.value(c, key)
    if case .object = previous {
      let keys = Config.keys.filter { $0.hasPrefix(key + ".") }.joined(separator: ", ")
      throw CLIError(.invalidInput, "\(key) is a section; set one of its keys: \(keys)")
    }
    try c.set(key, to: value)
    try ConfigStore.save(c)
    return ConfigChange(key: key, previous: previous, value: try c.value(at: key),
                        path: Paths.configFile.path, appReloaded: pingReload())
  }

  nonisolated func listConfig() throws -> ConfigList {
    let c = try config()
    let values = Dictionary(uniqueKeysWithValues: c.leaves().map { ($0.key, $0.value) })
    return ConfigList(path: Paths.configFile.path, exists: FileManager.default.fileExists(atPath: Paths.configFile.path), values: values)
  }

  /// The value at a dotted key; an unknown key is not_found (with the core's did-you-mean hint).
  static func value(_ c: Config, _ key: String) throws -> ConfigValue {
    do {
      return try c.value(at: key)
    } catch UtterError.invalidConfig(let message) where !Config.keys.contains(where: { $0 == key || $0.hasPrefix(key + ".") }) {
      throw CLIError(.notFound, message + "; `utter config list` shows every key")
    }
  }

  // MARK: - Microphones

  nonisolated func microphones() throws -> MicrophoneList {
    let chosen = try config().audio.inputDevice
    let devices = AudioInputs.list()
    let r = AudioInputs.resolve(chosen, devices: devices)
    return MicrophoneList(chosen: chosen, using: r.device?.name, chosenMissing: r.chosenMissing, microphones: devices)
  }

  /// `default` (or "") follows the system default input; anything else must match a connected
  /// microphone (UID, name, or part of a name) and is saved as its full name.
  nonisolated func setMicrophone(_ wanted: String) throws -> MicrophoneChange {
    let devices = AudioInputs.list()
    let value: String
    if AudioInputs.isDefault(wanted) {
      value = ""
    } else if let d = AudioInputs.match(wanted, in: devices) {
      value = d.name
    } else {
      let names = devices.map { "\"\($0.name)\"" }.joined(separator: ", ")
      throw CLIError(.notFound, "no microphone matches \"\(wanted)\"; connected: \(names.isEmpty ? "none" : names), or default")
    }
    let change = try setConfig(key: "audio.inputDevice", value: .string(value))
    let previous: String
    if case .string(let s) = change.previous { previous = s } else { previous = "" }
    return MicrophoneChange(chosen: value, previous: previous, using: AudioInputs.resolve(value, devices: devices).device?.name,
                            appReloaded: change.appReloaded)
  }

  // MARK: - Engines

  func engines() async throws -> EngineList {
    let c = try config()
    return EngineList(active: c.engine.active, engines: await EngineRegistry(config: c).list())
  }

  /// Config validation refuses openai until engine.openai.baseURL and model are set.
  func setEngine(_ id: String) async throws -> EngineChange {
    let id = try Self.engineID(id)
    let change = try setConfig(key: "engine.active", value: .string(id))
    let info = await EngineRegistry(config: try config()).list().first { $0.id == id }
    return EngineChange(active: id, previous: change.previous.description, installed: info?.installed ?? false, appReloaded: change.appReloaded)
  }

  /// Puts the engine's model on this Mac: downloaded, or installed `from` a local copy
  /// (whisper: the .bin file, sha256 checked; parakeet: the model folder; phonon: the
  /// Phonon-2-CoreML folder, sha256 checked).
  func download(engine: String?, from: String?, progress: EngineProgressHandler?) async throws -> EngineDownload {
    let c = try config()
    let id = try engine.map(Self.engineID) ?? c.engine.active
    let source = try from.map { try existingPath($0, directoryOK: id == "parakeet" || id == "phonon") }
    let registry = EngineRegistry(config: c, progress: progress)
    try await registry.download(id, from: source)
    // The running app loads the new model now, not at the next dictation.
    _ = pingReload()
    let model = await registry.model(of: id)
    let path = id == "whisper" ? ModelManager().whisperModelURL(model).path : nil
    return EngineDownload(engine: id, model: model, path: path, message: "\(id) \(model) is installed")
  }

  func prepare(engine: String?, progress: EngineProgressHandler?) async throws -> EnginePrepare {
    let c = try config()
    let id = try engine.map(Self.engineID) ?? c.engine.active
    let registry = EngineRegistry(config: c, progress: progress)
    try await Self.requireInstalled(id, registry)
    let start = Date()
    try await registry.prepare(id)
    let ms = Self.ms(since: start)
    let steps = await registry.loadSteps(id)
    return EnginePrepare(engine: id, model: await registry.model(of: id), ready: true, ms: ms, steps: steps.isEmpty ? nil : steps)
  }

  /// Engine + corrector on a file, the way dictation does it, without inserting or saving.
  /// (No LLM cleanup: that would send the text off the Mac.)
  func transcribe(path: String, engine: String?, progress: EngineProgressHandler? = nil) async throws -> TranscribeResult {
    let url = try existingFile(path)
    let c = try config()
    let id = try engine.map(Self.engineID) ?? c.engine.active
    let registry = EngineRegistry(config: c, progress: progress)
    try await Self.requireInstalled(id, registry)
    let audio = try AudioBuffer16k(contentsOf: url)
    let terms = c.dictionary.enabled ? ((try? await self.terms().terms) ?? []) : []
    let hints = c.dictionary.enabled && Self.wantsHints(id, c)
      ? PromptBuilder.hints(for: terms, maxTerms: c.engine.whisper.promptMaxTerms) : .none
    try await registry.prepare(id)
    let start = Date()
    let result = try await registry.transcribe(audio, prompt: hints, engine: id)
    let latency = Self.ms(since: start)
    let raw = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    let (final, corrections) = c.dictionary.enabled ? Corrector(terms: terms, phonetic: c.dictionary.phonetic).correct(raw) : (raw, [])
    return TranscribeResult(path: url.path, engine: id, model: result.model, rawText: raw, finalText: final,
                            corrections: corrections, audioMs: audio.durationMs, latencyMs: latency)
  }

  /// Same switches as DictationPipeline: each engine has its own flag for decode-time hints.
  static func wantsHints(_ id: String, _ c: Config) -> Bool {
    switch id {
    case "phonon": return false  // no decode-time vocabulary; the corrector still runs
    case "whisper": return c.engine.whisper.usePrompt
    case "parakeet": return c.engine.parakeet.useVocabulary
    default: return c.engine.openai.sendPrompt
    }
  }

  static func requireInstalled(_ id: String, _ registry: EngineRegistry) async throws {
    guard let info = await registry.list().first(where: { $0.id == id }), !info.installed else { return }
    if info.remote {
      throw CLIError(.invalidConfig, "the openai engine is not configured: set engine.openai.baseURL and engine.openai.model with `utter config set`")
    }
    throw CLIError(.modelMissing, "the \(id) model \(info.model) is not downloaded: run `utter engine download \(id)` (or `utter doctor --fix`)")
  }

  // MARK: - Helpers

  nonisolated func existingFile(_ path: String) throws -> URL {
    try existingPath(path, directoryOK: false)
  }

  nonisolated func existingPath(_ path: String, directoryOK: Bool) throws -> URL {
    let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), directoryOK || !isDir.boolValue else {
      throw CLIError(.notFound, "no such file: \(url.path)")
    }
    return url
  }

  static func engineID(_ raw: String) throws -> String {
    let id = raw.lowercased()
    guard Config.Engine.ids.contains(id) else {
      throw CLIError(.invalidInput, "unknown engine '\(raw)': use one of \(Config.Engine.ids.joined(separator: ", "))")
    }
    return id
  }

  static func uuid(_ s: String) throws -> UUID {
    guard let u = UUID(uuidString: s.trimmingCharacters(in: .whitespaces)) else {
      throw CLIError(.invalidInput, "'\(s)' is not a transcript id (a UUID, as shown by `utter history list`)")
    }
    return u
  }

  static func kind(for canonical: String) -> DictionaryTerm.Kind {
    canonical.hasPrefix("/") ? .command : .word
  }

  static func parseKind(_ raw: String) throws -> DictionaryTerm.Kind {
    guard let k = DictionaryTerm.Kind(rawValue: raw.lowercased()) else {
      throw CLIError(.invalidInput, "kind must be word or command, got \(raw)")
    }
    return k
  }

  /// Keeps order, drops case-insensitive duplicates.
  static func merge(_ a: [String], _ b: [String]) -> [String] {
    var seen = Set<String>()
    return (a + b).filter { seen.insert($0.lowercased()).inserted }
  }

  static func ms(since start: Date) -> Int { Int(Date().timeIntervalSince(start) * 1000) }

  /// The JSON mirror the store writes after every change; nil when there is none.
  static func mirrorTerms() -> [DictionaryTerm]? {
    guard FileManager.default.fileExists(atPath: Paths.dictionaryMirror.path) else { return nil }
    return try? DictionaryMirror().read()
  }

  static func lastSpooled() -> Transcript? {
    guard let text = try? String(contentsOf: Paths.spoolFile, encoding: .utf8) else { return nil }
    for line in text.split(separator: "\n").reversed() {
      if let t = try? UtterJSON.decoder().decode(Transcript.self, from: Data(line.utf8)) { return t }
    }
    return nil
  }
}

/// The dictionary import/export format: `[{canonical, heardAs, kind}]`.
struct PortableTerm: Codable, Sendable, Equatable {
  var canonical: String
  var heardAs: [String]?
  var kind: DictionaryTerm.Kind?
}

enum Redact {
  /// Drops a password from a database URL before it is shown.
  static func url(_ s: String) -> String {
    guard var c = URLComponents(string: s), c.password != nil else { return s }
    c.password = "***"
    return c.string ?? s
  }
}
