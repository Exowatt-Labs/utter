import ArgumentParser
import Foundation
import UtterCore

@main
struct UtterCLI: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "utter",
    abstract: "Control Utter, search your dictation history and fix the dictionary.",
    discussion: """
      Every command takes --json for one stable JSON object on stdout. Times are US Eastern.

      Exit codes: 0 ok, 1 error, 2 not found, 3 app not running, 4 database unavailable, \
      5 model missing, 64 bad arguments, 65 invalid config.
      """,
    version: UtterVersion.current,
    subcommands: [
      Status.self, Start.self, Stop.self, Toggle.self, Cancel.self, Dictate.self, Last.self,
      History.self, Dict.self, ConfigCommand.self, EngineCommand.self, MicCommand.self, Transcribe.self, DB.self,
      Doctor.self, MCPCommand.self, VersionCommand.self,
    ]
  )
}

struct VersionCommand: UtterCommand {
  static let configuration = CommandConfiguration(commandName: "version", abstract: "Print the Utter version.")
  @OptionGroup var output: OutputOptions

  func execute() async throws {
    try Out.emit(VersionResult(version: UtterVersion.current), json: output.json) { UtterVersion.current }
  }
}
