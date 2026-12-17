import Foundation

/// Parses `--since` / `--until` (and the MCP `since` / `until` arguments).
/// Accepts ISO 8601 date-times, bare dates (midnight US Eastern), relative ages
/// like `30m`, `24h`, `7d`, `2w`, and `now`, `today`, `yesterday` (Eastern).
enum TimeParser {
  static func parse(_ raw: String, now: Date = Date()) throws -> Date {
    let s = raw.trimmingCharacters(in: .whitespaces).lowercased()
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = Eastern.zone
    switch s {
    case "now": return now
    case "today": return cal.startOfDay(for: now)
    case "yesterday": return cal.date(byAdding: .day, value: -1, to: cal.startOfDay(for: now))!
    default: break
    }
    if let unit = s.last, let n = Double(s.dropLast()), n >= 0 {
      let seconds: Double? = switch unit {
      case "s": n
      case "m": n * 60
      case "h": n * 3600
      case "d": n * 86400
      case "w": n * 604_800
      default: nil
      }
      if let seconds { return now.addingTimeInterval(-seconds) }
    }
    if let date = isoDate(raw.trimmingCharacters(in: .whitespaces)) { return date }
    throw CLIError(.invalidInput, "can't read time '\(raw)': use ISO 8601 (2026-12-17 or 2026-12-17T09:30:00-05:00), a relative age (30m, 24h, 7d) or today/yesterday")
  }

  /// ISO 8601 with or without fractional seconds; a bare date or a time without an
  /// offset is read as US Eastern.
  static func isoDate(_ s: String) -> Date? {
    let withZone = ISO8601DateFormatter()
    withZone.formatOptions = [.withInternetDateTime]
    if let d = withZone.date(from: s) { return d }
    withZone.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = withZone.date(from: s) { return d }
    let local = DateFormatter()
    local.locale = Locale(identifier: "en_US_POSIX")
    local.timeZone = Eastern.zone
    for pattern in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
      local.dateFormat = pattern
      if let d = local.date(from: s) { return d }
    }
    return nil
  }
}
