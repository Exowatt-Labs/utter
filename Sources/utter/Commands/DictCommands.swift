import ArgumentParser
import Foundation
import UtterCore

struct Dict: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "The custom dictionary: words and slash commands Utter should spell your way.",
    subcommands: [DictList.self, DictAdd.self, DictFix.self, DictRemove.self, DictTest.self, DictImport.self, DictExport.self])
}

struct DictList: UtterCommand {
  static let configuration = CommandConfiguration(commandName: "list", abstract: "List dictionary terms.")
  @OptionGroup var output: OutputOptions

  func execute() async throws {
    let list = try await withService { try await $0.terms() }
    try Out.emit(list, json: output.json) {
      var lines = list.terms.sorted { $0.canonical.lowercased() < $1.canonical.lowercased() }.map(Human.term)
      if lines.isEmpty { lines = ["the dictionary is empty: add a word with `utter dict add <word>` or `utter dict fix <wrong> <right>`"] }
      if list.source == "mirror" { lines.append("(Postgres is down: read from the local mirror)") }
      return lines.joined(separator: "\n")
    }
  }
}

struct DictAdd: UtterCommand {
  static let configuration = CommandConfiguration(
    commandName: "add", abstract: "Add a word or /command (merges into an existing term).",
    discussion: "Example: utter dict add kubectl --heard-as \"cube control\" --heard-as \"cube cuddle\"")
  @OptionGroup var output: OutputOptions
  @Argument(help: "The right spelling. Start with / for a slash command.") var term: String
  @Option(name: .customLong("heard-as"), help: "A mishearing to map to this term (repeatable).") var heardAs: [String] = []
  @Option(help: "word or command (default: command when the term starts with /).") var kind: String?

  func execute() async throws {
    let r = try await withService { try await $0.add(term: term, heardAs: heardAs, kind: kind) }
    try Out.emit(r, json: output.json) { "added " + Human.term(r.term) }
  }
}

struct DictFix: UtterCommand {
  static let configuration = CommandConfiguration(
    commandName: "fix", abstract: "Utter misheard a word: map what it wrote to the right spelling.",
    discussion: """
      Adds <right> as a term if it is new and <wrong> to its heard-as list; future dictation is \
      corrected and the running app reloads at once. --last also re-corrects the latest transcript \
      (its raw text is kept). Example: utter dict fix "cube control" kubectl --last
      """)
  @OptionGroup var output: OutputOptions
  @Argument(help: "What Utter wrote.") var wrong: String
  @Argument(help: "The right spelling.") var right: String
  @Flag(help: "Also re-correct the latest transcript.") var last = false

  func execute() async throws {
    let r = try await withService { try await $0.fix(wrong: wrong, right: right, applyToLast: last) }
    try Out.emit(r, json: output.json) {
      var lines = ["\(r.wrong) → \(r.right)"]
      if last {
        lines.append(r.lastTranscript.map { "last transcript now: \($0.finalText)" } ?? "no transcript to re-correct")
      }
      if !r.appReloaded { lines.append("(the app is not running; it loads the dictionary at launch)") }
      return lines.joined(separator: "\n")
    }
  }
}

struct DictRemove: UtterCommand {
  static let configuration = CommandConfiguration(commandName: "remove", abstract: "Remove a term and its heard-as list.")
  @OptionGroup var output: OutputOptions
  @Argument(help: "The term's spelling, as in `utter dict list`.") var term: String

  func execute() async throws {
    let r = try await withService { try await $0.remove(term: term) }
    try Out.emit(r, json: output.json) { "removed \(r.term)" }
  }
}

struct DictTest: UtterCommand {
  static let configuration = CommandConfiguration(
    commandName: "test", abstract: "Show how the dictionary would correct some text (nothing is saved).")
  @OptionGroup var output: OutputOptions
  @Argument(help: "Text as a speech engine might write it.") var text: [String]

  func execute() async throws {
    let input = text.joined(separator: " ")
    let r = try await withService { try await $0.test(text: input) }
    try Out.emit(r, json: output.json) {
      var lines = [r.text]
      if !r.corrections.isEmpty { lines.append(Human.corrections(r.corrections).split(separator: "\n").map { "  " + $0 }.joined(separator: "\n")) }
      else { lines.append("  (no rule fired)") }
      if !r.dictionaryEnabled { lines.append("note: dictionary.enabled is false, so dictation skips these corrections") }
      return lines.joined(separator: "\n")
    }
  }
}

struct DictImport: UtterCommand {
  static let configuration = CommandConfiguration(
    commandName: "import", abstract: "Import terms from JSON: [{canonical, heardAs, kind}] (merges).")
  @OptionGroup var output: OutputOptions
  @Argument(help: "JSON file, or - for stdin.") var file: String

  func execute() async throws {
    let data: Data
    if file == "-" {
      data = FileHandle.standardInput.readDataToEndOfFile()
    } else {
      let url = try UtterService(source: "user").existingFile(file)
      data = try Data(contentsOf: url)
    }
    let items: [PortableTerm]
    do {
      items = try JSONDecoder().decode([PortableTerm].self, from: data)
    } catch {
      throw CLIError(.invalidInput, "expected a JSON array of {\"canonical\": ..., \"heardAs\": [...], \"kind\": \"word\"|\"command\"}: \(error.localizedDescription)")
    }
    let r = try await withService { try await $0.importTerms(items) }
    try Out.emit(r, json: output.json) { "imported \(r.imported) term\(r.imported == 1 ? "" : "s")" }
  }
}

struct DictExport: UtterCommand {
  static let configuration = CommandConfiguration(
    commandName: "export", abstract: "Export terms as JSON: [{canonical, heardAs, kind}].")
  @OptionGroup var output: OutputOptions
  @Option(name: [.short, .customLong("output")], help: "Write to this file instead of stdout.") var file: String?

  func execute() async throws {
    let terms = try await withService { try await $0.exportTerms() }
    let text = try JSON.string(terms)
    if let file {
      let url = URL(fileURLWithPath: (file as NSString).expandingTildeInPath)
      guard FileManager.default.createFile(atPath: url.path, contents: Data((text + "\n").utf8), attributes: [.posixPermissions: 0o600]) else {
        throw CLIError(.failed, "cannot write \(url.path)")
      }
      struct Written: Encodable { var path: String; var terms: Int }
      try Out.emit(Written(path: url.path, terms: terms.count), json: output.json) { "wrote \(terms.count) terms to \(url.path)" }
    } else {
      // The export format is JSON either way.
      Out.print(text)
    }
  }
}
