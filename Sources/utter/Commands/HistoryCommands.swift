import ArgumentParser
import Foundation
import UtterCore

struct History: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Your dictation history (the voice clipboard), kept in local Postgres.",
    subcommands: [HistoryList.self, HistorySearch.self, HistoryGet.self, HistoryDelete.self, HistoryExport.self])
}

struct HistoryFilters: ParsableArguments {
  @Option(help: "Only after this time: 2026-12-17, 2026-12-17T09:30, 24h, 7d, today, yesterday (US Eastern).")
  var since: String?
  @Option(help: "Only before this time (same forms as --since).")
  var until: String?
  @Option(help: "Only this app (name or bundle id).")
  var app: String?
  @Option(help: "Maximum results (1-500).")
  var limit = 20
  @Option(help: "nextCursor from the previous page.")
  var cursor: String?
}

private func printPage(_ page: TranscriptPage, json: Bool) throws {
  try Out.emit(page, json: json) {
    if page.transcripts.isEmpty { return "no transcripts" }
    var lines = page.transcripts.map(Human.line)
    if let next = page.nextCursor { lines.append("more: --cursor \(next)") }
    return lines.joined(separator: "\n")
  }
}

struct HistoryList: UtterCommand {
  static let configuration = CommandConfiguration(commandName: "list", abstract: "List transcripts, newest first.")
  @OptionGroup var output: OutputOptions
  @OptionGroup var filters: HistoryFilters

  func execute() async throws {
    let f = filters
    let page = try await withService {
      try await $0.search(query: nil, since: f.since, until: f.until, app: f.app, limit: f.limit, cursor: f.cursor)
    }
    try printPage(page, json: output.json)
  }
}

struct HistorySearch: UtterCommand {
  static let configuration = CommandConfiguration(commandName: "search", abstract: "Full-text search, newest first.")
  @OptionGroup var output: OutputOptions
  @Argument(help: "Words to find.") var query: [String]
  @OptionGroup var filters: HistoryFilters

  func execute() async throws {
    let f = filters
    let q = query.joined(separator: " ")
    let page = try await withService {
      try await $0.search(query: q, since: f.since, until: f.until, app: f.app, limit: f.limit, cursor: f.cursor)
    }
    try printPage(page, json: output.json)
  }
}

struct HistoryGet: UtterCommand {
  static let configuration = CommandConfiguration(commandName: "get", abstract: "Show one transcript.")
  @OptionGroup var output: OutputOptions
  @Argument(help: "Transcript id.") var id: String

  func execute() async throws {
    let t = try await withService { try await $0.get(id: id) }
    try Out.emit(TranscriptResult(transcript: t), json: output.json) { Human.detail(t) }
  }
}

struct HistoryDelete: UtterCommand {
  static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete one transcript for good.")
  @OptionGroup var output: OutputOptions
  @Argument(help: "Transcript id.") var id: String

  func execute() async throws {
    let r = try await withService { try await $0.delete(id: id) }
    try Out.emit(r, json: output.json) { "deleted \(r.id.uuidString.lowercased())" }
  }
}

struct HistoryExport: UtterCommand {
  static let configuration = CommandConfiguration(
    commandName: "export", abstract: "Export transcripts as JSON lines or Markdown (to stdout or --output).")
  @OptionGroup var output: OutputOptions
  @Option(help: "jsonl or md.") var format = "jsonl"
  @Option(help: "Start of the range (same forms as history list --since).") var since: String?
  @Option(help: "End of the range.") var until: String?
  @Option(name: [.short, .customLong("output")], help: "Write to this file instead of stdout.") var file: String?

  func execute() async throws {
    let r = try await withService { try await $0.export(format: format, since: since, until: until) }
    if let file {
      let url = URL(fileURLWithPath: (file as NSString).expandingTildeInPath)
      // History is private: the file is readable only by you.
      guard FileManager.default.createFile(atPath: url.path, contents: Data(r.text.utf8), attributes: [.posixPermissions: 0o600]) else {
        throw CLIError(.failed, "cannot write \(url.path)")
      }
      struct Written: Encodable { var format: String; var path: String; var bytes: Int }
      try Out.emit(Written(format: r.format, path: url.path, bytes: r.text.utf8.count), json: output.json) {
        "wrote \(url.path)"
      }
    } else if output.json {
      Out.print(try JSON.string(r))
    } else {
      FileHandle.standardOutput.write(Data(r.text.utf8))
    }
  }
}
