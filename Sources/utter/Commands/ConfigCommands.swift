import ArgumentParser
import Foundation
import UtterCore

struct ConfigCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "config",
    abstract: "Read and change ~/.config/utter/config.json (validated; the app applies changes at once).",
    subcommands: [ConfigGet.self, ConfigSet.self, ConfigListCommand.self, ConfigPathCommand.self, ConfigEdit.self])
}

struct ConfigGet: UtterCommand {
  static let configuration = CommandConfiguration(commandName: "get", abstract: "Print a value by dotted key (or the whole config).")
  @OptionGroup var output: OutputOptions
  @Argument(help: "Dotted key, e.g. hotkey.key or engine.whisper.model.") var key: String?

  func execute() async throws {
    let r = try UtterService(source: "user").getConfig(key: key)
    try Out.emit(r, json: output.json) { r.value.description }
  }
}

struct ConfigSet: UtterCommand {
  static let configuration = CommandConfiguration(
    commandName: "set", abstract: "Set a value by dotted key.",
    discussion: "Examples: utter config set hotkey.key ctrl+opt+space; utter config set history.retentionDays 30")
  @OptionGroup var output: OutputOptions
  @Argument(help: "Dotted key.") var key: String
  @Argument(help: "New value; converted to the key's type.") var value: String

  func execute() async throws {
    let r = try UtterService(source: "user").setConfig(key: key, value: .string(value))
    try Out.emit(r, json: output.json) { "\(r.key) = \(r.value.description) (was \(r.previous.description))" }
  }
}

struct ConfigListCommand: UtterCommand {
  static let configuration = CommandConfiguration(commandName: "list", abstract: "Print every key and value.")
  @OptionGroup var output: OutputOptions

  func execute() async throws {
    let r = try UtterService(source: "user").listConfig()
    try Out.emit(r, json: output.json) {
      let width = (r.values.keys.map(\.count).max() ?? 0) + 2
      var lines = r.values.keys.sorted().map { Fmt.pad($0, width) + r.values[$0]!.description }
      if !r.exists { lines.append("(defaults: \(r.path) does not exist yet)") }
      return lines.joined(separator: "\n")
    }
  }
}

struct ConfigPathCommand: UtterCommand {
  static let configuration = CommandConfiguration(commandName: "path", abstract: "Print the config file's path.")
  @OptionGroup var output: OutputOptions

  func execute() async throws {
    let r = ConfigPath(path: Paths.configFile.path, exists: FileManager.default.fileExists(atPath: Paths.configFile.path))
    try Out.emit(r, json: output.json) { r.path }
  }
}

struct ConfigEdit: UtterCommand {
  static let configuration = CommandConfiguration(
    commandName: "edit", abstract: "Edit the config in $VISUAL / $EDITOR; it is saved only if it is valid.")
  @OptionGroup var output: OutputOptions

  func execute() async throws {
    let service = UtterService(source: "user")
    let current = try service.config()
    try Paths.ensureDirectory(Paths.configDir)
    // Edit a copy so the app never hot-reloads a half-written or invalid file.
    let draft = Paths.configDir.appendingPathComponent(".config.edit.json")
    let start = FileManager.default.fileExists(atPath: Paths.configFile.path)
      ? try Data(contentsOf: Paths.configFile) : try ConfigStore.encode(current)
    guard FileManager.default.createFile(atPath: draft.path, contents: start, attributes: [.posixPermissions: 0o600]) else {
      throw CLIError(.failed, "cannot write \(draft.path)")
    }
    defer { try? FileManager.default.removeItem(at: draft) }
    let env = ProcessInfo.processInfo.environment
    let editor = [env["VISUAL"], env["EDITOR"]].compactMap { $0 }.first { !$0.isEmpty } ?? "vi"

    while true {
      let p = Process()
      p.executableURL = URL(fileURLWithPath: "/bin/sh")
      p.arguments = ["-c", "\(editor) \"$1\"", "utter-edit", draft.path]
      try p.run()
      p.waitUntilExit()
      guard p.terminationStatus == 0 else { throw CLIError(.failed, "\(editor) exited with \(p.terminationStatus); config unchanged") }
      do {
        // decode rejects unknown keys, wrong types and invalid values, naming the key.
        let next = try ConfigStore.decode(Data(contentsOf: draft))
        if next != current { try ConfigStore.save(next) }
        let r = ConfigChange(key: "", previous: current.tree, value: next.tree,
                             path: Paths.configFile.path, appReloaded: next != current && service.pingReload())
        try Out.emit(r, json: output.json) { next == current ? "no changes" : "saved \(r.path)" }
        return
      } catch {
        let e = CLIError.wrap(error)
        Out.err("utter: \(e.message)")
        guard isatty(STDIN_FILENO) == 1 else { throw CLIError(.invalidConfig, "\(e.message); config unchanged") }
        FileHandle.standardError.write(Data("Edit again? [Y/n] ".utf8))
        let answer = readLine()?.lowercased() ?? "n"
        if answer.hasPrefix("n") { throw CLIError(.invalidConfig, "config unchanged") }
      }
    }
  }
}
