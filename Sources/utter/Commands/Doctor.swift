import ArgumentParser
import Foundation
import UtterCore

struct DoctorCheck: Codable, Sendable {
  enum State: String, Codable, Sendable { case ok, warn, fail, fixed, skipped }
  var name: String
  var state: State
  var detail: String
  /// What to do about it, when not ok.
  var fix: String?
}

struct DoctorReport: Codable, Sendable {
  /// False when any check failed.
  var ok: Bool
  var checks: [DoctorCheck]
}

struct Doctor: UtterCommand {
  static let configuration = CommandConfiguration(
    abstract: "Check the app, permissions, database, model, hotkey and socket (exit 1 if anything failed).",
    discussion: "--fix creates and migrates the database, drains the spool and downloads the missing model.")
  @OptionGroup var output: OutputOptions
  @Flag(help: "Repair what can be repaired from here.") var fix = false

  func execute() async throws {
    let progress = fix ? ProgressLine.handler(json: output.json) : nil
    let report = await withServiceNoThrow { await Doctor.run(service: $0, fix: fix, progress: progress) }
    ProgressLine.clear(json: output.json)
    try Out.emit(report, json: output.json) {
      report.checks.map { c in
        let mark = switch c.state { case .ok: "ok   "; case .fixed: "fixed"; case .warn: "warn "; case .fail: "FAIL "; case .skipped: "skip " }
        var line = "\(mark)  \(Fmt.pad(c.name, 17)) \(c.detail)"
        if let f = c.fix { line += "\n       \(String(repeating: " ", count: 17)) → \(f)" }
        return line
      }.joined(separator: "\n")
    }
    if !report.ok { throw ExitCode.failure }
  }

  static func run(service: UtterService, fix: Bool, progress: EngineProgressHandler?) async -> DoctorReport {
    var checks: [DoctorCheck] = []

    // Config first: everything else reads it.
    var config = Config()
    do {
      // load validates: unknown keys, wrong types and bad values fail here.
      config = try service.config()
      let exists = FileManager.default.fileExists(atPath: Paths.configFile.path)
      checks.append(.init(name: "config", state: .ok, detail: exists ? Paths.configFile.path : "defaults (\(Paths.configFile.path) not created yet)"))
    } catch {
      checks.append(.init(name: "config", state: .fail, detail: CLIError.wrap(error).message, fix: "`utter config edit`"))
    }

    // App and socket.
    var status: AppStatus?
    do {
      let s = try service.status()
      status = s.status
      if s.running, let st = s.status {
        checks.append(.init(name: "app", state: .ok, detail: "running, Utter \(st.version) (pid \(st.pid)), \(st.state.rawValue)"))
      } else {
        checks.append(.init(name: "app", state: .fail, detail: "not running", fix: "`open -a Utter`"))
      }
    } catch {
      checks.append(.init(name: "app", state: .fail, detail: CLIError.wrap(error).message, fix: "quit and reopen Utter"))
    }
    checks.append(socketCheck(appRunning: status != nil))

    // Permissions, as the app sees them (a CLI process has its own TCC identity).
    let panes = [
      ("microphone", "Microphone", status?.permissions?.microphone),
      ("accessibility", "Accessibility", status?.permissions?.accessibility),
      ("input monitoring", "Input Monitoring", status?.permissions?.inputMonitoring),
    ]
    for (name, pane, value) in panes {
      guard let status else {
        checks.append(.init(name: name, state: .skipped, detail: "start Utter to check"))
        continue
      }
      guard let value else {
        checks.append(.init(name: name, state: .skipped, detail: "Utter \(status.version) does not report permissions"))
        continue
      }
      let fixText = "System Settings → Privacy & Security → \(pane) → turn on Utter"
      switch value {
      case "granted": checks.append(.init(name: name, state: .ok, detail: "granted"))
      case "not_determined": checks.append(.init(name: name, state: .warn, detail: "not asked yet; Utter asks on first use", fix: fixText))
      default: checks.append(.init(name: name, state: .fail, detail: value.replacingOccurrences(of: "_", with: " "), fix: fixText))
      }
    }

    checks.append(contentsOf: await databaseChecks(config: config, fix: fix))
    checks.append(await modelCheck(service: service, config: config, fix: fix, progress: progress))
    checks.append(hotkeyCheck(config))

    return DoctorReport(ok: !checks.contains { $0.state == .fail }, checks: checks)
  }

  static func socketCheck(appRunning: Bool) -> DoctorCheck {
    let path = Paths.controlSocket.path
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
      return .init(name: "control socket", state: appRunning ? .warn : .skipped, detail: "\(path) missing")
    }
    let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
    if attrs[.type] as? FileAttributeType != .typeSocket {
      return .init(name: "control socket", state: .fail, detail: "\(path) is not a socket", fix: "remove it and restart Utter")
    }
    if !appRunning {
      return .init(name: "control socket", state: .warn, detail: "\(path) is left over from a previous run", fix: "`open -a Utter` replaces it")
    }
    if mode & 0o077 != 0 {
      return .init(name: "control socket", state: .warn, detail: String(format: "mode %o, expected 600", mode), fix: "restart Utter")
    }
    return .init(name: "control socket", state: .ok, detail: path)
  }

  /// Connecting also creates the database and runs migrations, as the app does at launch. Only
  /// --fix may start Homebrew Postgres.
  static func databaseChecks(config: Config, fix: Bool) async -> [DoctorCheck] {
    guard config.history.enabled else {
      return [.init(name: "database", state: .skipped, detail: "history is off (history.enabled = false)")]
    }
    let history = HistoryService(config: config)
    let state = await history.start(startServer: fix)
    let s = await history.status()
    await history.close()
    var checks: [DoctorCheck] = []
    if s.reachable {
      let detail = "\(s.database) ready, \(Fmt.count(s.rowCount ?? 0, "transcript")), schema v\(s.schemaVersion ?? 0)"
      checks.append(.init(name: "database", state: .ok, detail: detail))
    } else {
      var why = s.error ?? "unreachable"
      if case .unavailable(let reason) = state { why = reason }
      checks.append(.init(name: "database", state: .fail, detail: "\(s.database): \(why)",
                          fix: Self.databaseFix(config: config, why: why, fixed: fix)))
    }
    if s.spoolLines > 0 {
      checks.append(.init(name: "spool", state: .warn, detail: "\(Fmt.count(s.spoolLines, "transcript")) waiting in \(Paths.spoolFile.path)",
                          fix: s.reachable ? "lines Postgres rejected stay there; see the file" : "they are saved when Postgres is back"))
    }
    return checks
  }

  static func databaseFix(config: Config, why: String, fixed: Bool) -> String {
    let managed = (try? DatabaseLocation(url: config.history.databaseURL))?.isManaged ?? false
    if managed {
      if ManagedPostgres.binDirectory() == nil { return "`brew install postgresql@18`, then `utter doctor --fix`" }
      return fixed ? "see \(ManagedPostgres.logFile.path)" : "`utter doctor --fix` starts Utter's Postgres and creates the database"
    }
    if why.contains("Password") || why.contains("password") || why.contains("authentication") {
      return "that server wants a password: put it in history.databaseURL, or `utter config set history.databaseURL \"\"` to let Utter run its own Postgres"
    }
    return fixed ? "`brew services start postgresql@18` and check `brew services list`" : "`utter doctor --fix` starts Postgres and creates the database"
  }

  static func modelCheck(service: UtterService, config: Config, fix: Bool, progress: EngineProgressHandler?) async -> DoctorCheck {
    let id = config.engine.active
    let name = "model (\(id))"
    let installed = await EngineRegistry(config: config).list().first { $0.id == id }?.installed ?? false
    if installed { return .init(name: name, state: .ok, detail: id == "openai" ? config.engine.openai.baseURL : "installed") }
    if id == "openai" {
      return .init(name: name, state: .fail, detail: "engine.openai.baseURL or engine.openai.model is empty", fix: "`utter config set engine.openai.baseURL <url>` or `utter engine use whisper`")
    }
    guard fix else { return .init(name: name, state: .fail, detail: "not downloaded", fix: "`utter engine download` or `utter doctor --fix`") }
    do {
      let r = try await service.download(engine: id, from: nil, progress: progress)
      return .init(name: name, state: .fixed, detail: r.message)
    } catch {
      return .init(name: name, state: .fail, detail: CLIError.wrap(error).message, fix: "`utter engine download`")
    }
  }

  static func hotkeyCheck(_ config: Config) -> DoctorCheck {
    let key = config.hotkey.key
    do {
      _ = try HotkeySpec.parse(key)
    } catch {
      return .init(name: "hotkey", state: .fail, detail: CLIError.wrap(error).message, fix: "`utter config set hotkey.key right_option`")
    }
    // macOS can claim Fn (🌐) for itself; Utter needs "Do Nothing" to see it as a plain key.
    if key.lowercased() == "fn", fnUsage() != 0 {
      return .init(name: "hotkey", state: .warn, detail: "fn is taken by macOS",
                   fix: "System Settings → Keyboard → Press 🌐 key to → Do Nothing")
    }
    return .init(name: "hotkey", state: .ok, detail: "\(key) (\(config.hotkey.mode.rawValue))")
  }

  /// `AppleFnUsageType`: 0 means "Do Nothing". nil when unset (macOS then uses its default).
  static func fnUsage() -> Int? {
    UserDefaults(suiteName: "com.apple.HIToolbox")?.object(forKey: "AppleFnUsageType") as? Int
  }
}
