import ArgumentParser
import Foundation
import UtterCore

/// Runs `body` with a service and always closes its database connection.
func withService<T>(_ body: (UtterService) async throws -> T) async throws -> T {
  let service = UtterService(source: "user")
  do {
    let result = try await body(service)
    await service.close()
    return result
  } catch {
    await service.close()
    throw error
  }
}

struct Status: UtterCommand {
  static let configuration = CommandConfiguration(
    abstract: "Show what the Utter app is doing (exit 3 when it is not running).")
  @OptionGroup var output: OutputOptions

  func execute() async throws {
    let result = try UtterService(source: "user").status()
    try Out.emit(result, json: output.json) {
      result.status.map(Human.status) ?? CLIError.appNotRunningMessage
    }
    if !result.running { throw ExitCode(CLIError.appNotRunning.exitCode) }
  }
}

/// start / stop / toggle / cancel share one shape.
protocol ControlCommand: UtterCommand {
  static var request: ControlRequest { get }
}

extension ControlCommand {
  func execute() async throws {
    let result = try UtterService(source: "user").command(Self.request)
    try Out.emit(result, json: output.json) {
      result.status.map { "Utter: \($0.state.rawValue)" } ?? result.message ?? "ok"
    }
  }
}

struct Start: ControlCommand {
  static let configuration = CommandConfiguration(abstract: "Start recording, as if the hotkey were pressed.")
  static let request = ControlRequest.start
  @OptionGroup var output: OutputOptions
}

struct Stop: ControlCommand {
  static let configuration = CommandConfiguration(abstract: "Stop recording, transcribe and insert at the cursor.")
  static let request = ControlRequest.stop
  @OptionGroup var output: OutputOptions
}

struct Toggle: ControlCommand {
  static let configuration = CommandConfiguration(abstract: "Start recording, or stop if already recording.")
  static let request = ControlRequest.toggle
  @OptionGroup var output: OutputOptions
}

struct Cancel: ControlCommand {
  static let configuration = CommandConfiguration(abstract: "Stop recording and throw the audio away.")
  static let request = ControlRequest.cancel
  @OptionGroup var output: OutputOptions
}

struct Dictate: UtterCommand {
  static let configuration = CommandConfiguration(
    abstract: "Have the app dictate a WAV file: full pipeline, saved to history and inserted at the cursor.",
    discussion: "The end-to-end test path without a microphone. Use `utter transcribe` to only see the text.")
  @OptionGroup var output: OutputOptions
  @Argument(help: "WAV file to dictate.") var wav: String

  func execute() async throws {
    let result = try UtterService(source: "user").dictate(path: wav)
    try Out.emit(result, json: output.json) { result.transcript?.finalText ?? result.message ?? "ok" }
  }
}

struct Last: UtterCommand {
  static let configuration = CommandConfiguration(
    abstract: "Print the latest transcript's text (pipe it: `utter last | pbcopy`).")
  @OptionGroup var output: OutputOptions

  func execute() async throws {
    let t = try await withService { try await $0.last() }
    try Out.emit(TranscriptResult(transcript: t), json: output.json) { t.finalText }
  }
}
