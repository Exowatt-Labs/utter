import ArgumentParser
import Foundation
import UtterCore

/// One error type for the CLI and the MCP server, so both report the same codes.
struct CLIError: Error, CustomStringConvertible {
  enum Code: String, Codable, Sendable {
    case failed = "error"
    case notFound = "not_found"
    case appNotRunning = "app_not_running"
    case databaseUnavailable = "database_unavailable"
    case modelMissing = "model_missing"
    case invalidInput = "invalid_input"
    case invalidConfig = "invalid_config"
    case engineFailed = "engine_error"
  }

  var code: Code
  var message: String

  init(_ code: Code, _ message: String) {
    self.code = code
    self.message = message
  }

  var description: String { message }

  /// Documented in docs/cli.md; keep in sync.
  var exitCode: Int32 {
    switch code {
    case .failed, .engineFailed: 1
    case .notFound: 2
    case .appNotRunning: 3
    case .databaseUnavailable: 4
    case .modelMissing: 5
    case .invalidInput: 64  // EX_USAGE, same as argument-parser's usage errors
    case .invalidConfig: 65  // EX_DATAERR
    }
  }

  static let appNotRunningMessage = "Utter app is not running — start it with `open -a Utter`"

  static var appNotRunning: CLIError { CLIError(.appNotRunning, appNotRunningMessage) }

  /// Maps any error from the core into a CLIError so the output stays uniform.
  static func wrap(_ error: Error) -> CLIError {
    if let e = error as? CLIError { return e }
    if let e = error as? UtterError {
      let message = e.errorDescription ?? String(describing: e)
      switch e {
      case .invalidConfig: return CLIError(.invalidConfig, message)
      case .databaseUnavailable: return CLIError(.databaseUnavailable, message + " (see `utter doctor`)")
      case .engineUnavailable: return CLIError(.engineFailed, message)
      case .notImplemented, .io: return CLIError(.failed, message)
      }
    }
    if let e = error as? StoreError {
      let message = e.errorDescription ?? String(describing: e)
      switch e {
      case .invalid: return CLIError(.invalidInput, message)
      case .notFound: return CLIError(.notFound, message)
      case .timeout: return CLIError(.databaseUnavailable, message)
      }
    }
    if let e = error as? ControlClient.ClientError {
      if case .appNotRunning = e { return .appNotRunning }
      return CLIError(.failed, e.errorDescription ?? String(describing: e))
    }
    if let e = error as? LocalizedError, let message = e.errorDescription { return CLIError(.failed, message) }
    return CLIError(.failed, String(describing: error))
  }
}

struct ErrorBody: Encodable {
  struct Inner: Encodable { var code: String; var message: String }
  var error: Inner
}

extension OutputOptions {
  /// Prints the error in the chosen format and returns the exit code to throw.
  func fail(_ error: Error) -> Error {
    // argument-parser's own errors (help, usage, explicit exit codes) pass through untouched.
    if error is ExitCode || error is ValidationError || error is CleanExit { return error }
    let e = CLIError.wrap(error)
    if json {
      let body = ErrorBody(error: .init(code: e.code.rawValue, message: e.message))
      Out.print((try? JSON.string(body)) ?? #"{"error":{"code":"error","message":"unencodable error"}}"#)
    } else {
      Out.err("utter: \(e.message)")
    }
    return ExitCode(e.exitCode)
  }
}

/// Every command body runs through this so errors print once, in the right format.
protocol UtterCommand: AsyncParsableCommand {
  var output: OutputOptions { get }
  func execute() async throws
}

extension UtterCommand {
  func run() async throws {
    do {
      try await execute()
    } catch {
      throw output.fail(error)
    }
  }
}
