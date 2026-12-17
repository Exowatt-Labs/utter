import ArgumentParser
import Foundation
import UtterCore

/// `--json` on every command. JSON goes to stdout as one object; humans get short text.
struct OutputOptions: ParsableArguments {
  @Flag(name: .long, help: "Print one stable JSON object instead of text.")
  var json = false
}

/// Everything user-facing is US Eastern, including the offset written into JSON dates.
enum Eastern {
  static let zone = TimeZone(identifier: "America/New_York")!

  static func iso(_ date: Date) -> String {
    let f = ISO8601DateFormatter()
    f.timeZone = zone
    f.formatOptions = [.withInternetDateTime]
    return f.string(from: date)
  }

  private static func format(_ date: Date, _ pattern: String) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = zone
    f.dateFormat = pattern
    return f.string(from: date)
  }

  /// "2026-12-17 18:40 ET": compact and sortable, for lists.
  static func short(_ date: Date) -> String { format(date, "yyyy-MM-dd HH:mm") + " ET" }

  /// "Thu Dec 17, 6:40:12 PM ET", for single records.
  static func long(_ date: Date) -> String { format(date, "EEE MMM d, h:mm:ss a") + " ET" }
}

enum JSON {
  static func encoder(pretty: Bool = true) -> JSONEncoder {
    let e = JSONEncoder()
    e.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
    e.dateEncodingStrategy = .custom { date, encoder in
      var c = encoder.singleValueContainer()
      try c.encode(Eastern.iso(date))
    }
    return e
  }

  static func decoder() -> JSONDecoder {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .custom { decoder in
      let c = try decoder.singleValueContainer()
      let s = try c.decode(String.self)
      if let date = TimeParser.isoDate(s) { return date }
      throw DecodingError.dataCorruptedError(in: c, debugDescription: "not an ISO 8601 date: \(s)")
    }
    return d
  }

  static func string<T: Encodable>(_ value: T, pretty: Bool = true) throws -> String {
    String(decoding: try encoder(pretty: pretty).encode(value), as: UTF8.self)
  }
}

enum Out {
  static func print(_ text: String) {
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
  }

  static func err(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
  }

  /// Emits `value` as JSON when asked, otherwise the human text.
  static func emit<T: Encodable>(_ value: T, json: Bool, human: () -> String) throws {
    if json {
      print(try JSON.string(value))
    } else {
      let text = human()
      if !text.isEmpty { print(text) }
    }
  }
}

/// Text helpers for the human format.
enum Fmt {
  static func oneLine(_ s: String, max: Int = 80) -> String {
    let flat = s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
    return flat.count > max ? String(flat.prefix(max - 1)) + "…" : flat
  }

  static func pad(_ s: String, _ width: Int) -> String {
    s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
  }

  /// "1 transcript", "3 transcripts".
  static func count(_ n: Int, _ noun: String) -> String {
    "\(n) \(noun)\(n == 1 ? "" : "s")"
  }

  static func bytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
  }
}

extension ConfigValue {
  /// Any Encodable as a JSON value in the CLI's style (Eastern dates), for MCP results.
  static func from<T: Encodable>(_ value: T) throws -> ConfigValue {
    try JSONDecoder().decode(ConfigValue.self, from: JSON.encoder(pretty: false).encode(value))
  }
}

/// Engine progress on stderr, one rewritten line, for a human at a terminal (never with --json).
enum ProgressLine {
  static func handler(json: Bool) -> EngineProgressHandler? {
    guard !json, isatty(STDERR_FILENO) == 1 else { return nil }
    return { p in
      let percent = p.fraction.map { String(format: " %3.0f%%", $0 * 100) } ?? ""
      FileHandle.standardError.write(Data("\r\u{1B}[K\(p.detail)\(percent)".utf8))
    }
  }

  /// Clears the line when progress was shown.
  static func clear(json: Bool) {
    if !json, isatty(STDERR_FILENO) == 1 { FileHandle.standardError.write(Data("\r\u{1B}[K".utf8)) }
  }
}
