import ArgumentParser
import Foundation
import UtterCore

struct MicCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "mic",
    abstract: "Pick the microphone Utter records from (default: the system default input).",
    subcommands: [MicList.self, MicUse.self])
}

struct MicList: UtterCommand {
  static let configuration = CommandConfiguration(commandName: "list", abstract: "List microphones; * marks the one dictation uses.")
  @OptionGroup var output: OutputOptions

  func execute() async throws {
    let r = try UtterService(source: "user").microphones()
    try Out.emit(r, json: output.json) {
      var lines = r.microphones.map { m in
        "\(m.name == r.using ? "*" : " ") \(m.name)\(m.isDefault ? "  (system default)" : "")"
      }
      if r.microphones.isEmpty { lines.append("no microphones found") }
      lines.append("")
      if r.chosen.isEmpty {
        lines.append("following the system default; pick one with `utter mic use \"<name>\"`")
      } else if r.chosenMissing {
        lines.append("chosen: \(r.chosen) (not connected, using the system default until it is back)")
      } else {
        lines.append("chosen: \(r.chosen); back to the system default with `utter mic use default`")
      }
      return lines.joined(separator: "\n")
    }
  }
}

struct MicUse: UtterCommand {
  static let configuration = CommandConfiguration(
    commandName: "use",
    abstract: "Record from this microphone (a name, part of one, or default).",
    discussion: "Example: utter mic use \"MacBook Pro Microphone\"; utter mic use yeti; utter mic use default")
  @OptionGroup var output: OutputOptions
  @Argument(help: "A connected microphone's name (or part of it, or its UID), or default.") var microphone: String

  func execute() async throws {
    let r = try UtterService(source: "user").setMicrophone(microphone)
    try Out.emit(r, json: output.json) {
      let now = r.chosen.isEmpty ? "system default (\(r.using ?? "none"))" : r.chosen
      let was = r.previous.isEmpty ? "system default" : r.previous
      return "microphone: \(now) (was \(was))"
    }
  }
}
