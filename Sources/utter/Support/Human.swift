import Foundation
import UtterCore

/// The concise text format. Times are US Eastern.
enum Human {
  static func appName(_ t: Transcript) -> String {
    t.appName ?? t.appBundleId ?? "-"
  }

  /// `2026-12-17 18:40 ET  <id>  Slack  text…`
  static func line(_ t: Transcript) -> String {
    "\(Eastern.short(t.createdAt))  \(t.id.uuidString)  \(Fmt.pad(Fmt.oneLine(appName(t), max: 14), 14))  \(Fmt.oneLine(t.finalText, max: 70))"
  }

  static func detail(_ t: Transcript) -> String {
    var lines = [
      "id        \(t.id.uuidString)",
      "time      \(Eastern.long(t.createdAt))",
      "app       \(appName(t))",
      "engine    \(t.engine) \(t.model), \(t.audioMs) ms audio, \(t.latencyMs) ms latency",
    ]
    if t.rawText != t.finalText { lines.append("heard     \(t.rawText)") }
    if !t.corrections.isEmpty { lines.append("fixes     " + corrections(t.corrections, separator: "; ")) }
    lines.append("")
    lines.append(t.finalText)
    return lines.joined(separator: "\n")
  }

  static func corrections(_ cs: [Correction], separator: String = "\n") -> String {
    cs.map { "\($0.from) → \($0.to) (\($0.kind.rawValue))" }.joined(separator: separator)
  }

  static func term(_ t: DictionaryTerm) -> String {
    var s = t.canonical
    if t.kind == .command { s += "  [command]" }
    if !t.heardAs.isEmpty { s += "  ← " + t.heardAs.joined(separator: ", ") }
    if !t.enabled { s += "  (disabled)" }
    return s
  }

  static func status(_ s: AppStatus) -> String {
    var lines = [
      "Utter \(s.version) (pid \(s.pid)): \(s.state.rawValue)",
      "engine       \(s.engine) \(s.model)\(s.engineReady ? "" : " (\(s.engineStatus ?? "loading"))")",
      "hotkey       \(s.hotkey) (\(s.mode.rawValue))",
      "microphone   \(s.microphone ?? "system default")",
      "history      \(s.database)\(s.spooled > 0 ? ", \(s.spooled) spooled" : "")",
    ]
    if let p = s.permissions {
      let show = { (s: String) in s.replacingOccurrences(of: "_", with: " ") }
      lines.append("permissions  microphone \(show(p.microphone)), accessibility \(show(p.accessibility)), input monitoring \(show(p.inputMonitoring))")
    }
    return lines.joined(separator: "\n")
  }
}
