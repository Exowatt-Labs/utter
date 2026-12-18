import ArgumentParser
import Foundation
import MCP
import System
import UtterCore

/// `utter mcp`: the MCP server over stdio.
struct MCPCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "mcp",
    abstract: "Run the MCP server on stdio, for agents.",
    discussion: "Add it to an MCP client as command `utter` with args [\"mcp\"]. See docs/mcp.md.")

  func run() async throws {
    // Only protocol messages may reach the client's stdout. Keep the real stdout for the
    // transport and point fd 1 at stderr, so a stray print in a dependency can't corrupt it.
    let protocolOut = dup(STDOUT_FILENO)
    dup2(STDERR_FILENO, STDOUT_FILENO)

    let service = UtterService(source: "agent")
    let server = await MCPServer.make(service: service)
    try await server.start(transport: StdioTransport(input: .standardInput, output: FileDescriptor(rawValue: protocolOut)))
    await server.waitUntilCompleted()
    // stdin closed: let calls already running send their answers before exiting.
    await MCPServer.inFlight.drain(timeout: 60)
    await service.close()
  }
}

enum MCPServer {
  static let inFlight = InFlight()

  static func make(service: UtterService) async -> Server {
    let server = Server(
      name: "utter",
      version: UtterVersion.current,
      instructions: ToolCatalog.serverInstructions,
      capabilities: .init(tools: .init(listChanged: false)))
    await server.withMethodHandler(ListTools.self) { _ in .init(tools: ToolCatalog.tools) }
    await server.withMethodHandler(CallTool.self) { params in
      await inFlight.enter()
      let result = await call(params.name, arguments: params.arguments ?? [:], service: service)
      await inFlight.leave()
      return result
    }
    return server
  }

  /// Runs one tool and turns the outcome (or the error) into a tool result. Errors are tool
  /// results with isError, so the agent sees the message and the code.
  static func call(_ name: String, arguments: [String: Value], service: UtterService) async -> CallTool.Result {
    do {
      let value = try await dispatch(name, Args(arguments), service)
      let text = (try? JSON.string(value, pretty: false)) ?? "{}"
      return .init(content: [.text(text: text, annotations: nil, _meta: nil)], structuredContent: Optional(value.mcp), isError: false)
    } catch {
      let e = CLIError.wrap(error)
      let body: ConfigValue = .object(["error": .object(["code": .string(e.code.rawValue), "message": .string(e.message)])])
      return .init(content: [.text(text: "\(e.code.rawValue): \(e.message)", annotations: nil, _meta: nil)], structuredContent: Optional(body.mcp), isError: true)
    }
  }

  static func dispatch(_ name: String, _ a: Args, _ s: UtterService) async throws -> ConfigValue {
    switch name {
    case "status":
      return try .from(s.status())
    case "get_last_transcript":
      return try .from(TranscriptResult(transcript: await s.last()))
    case "search_history":
      return try .from(await s.search(query: a.string("query"), since: a.string("since"), until: a.string("until"),
                                      app: a.string("app"), limit: try a.int("limit"), cursor: a.string("cursor")))
    case "get_transcript":
      return try .from(TranscriptResult(transcript: await s.get(id: try a.required("id"))))
    case "delete_transcript":
      return try .from(await s.delete(id: try a.required("id")))
    case "export_history":
      return try .from(await s.export(format: a.string("format"), since: a.string("since"), until: a.string("until")))
    case "list_dictionary":
      return try .from(await s.terms())
    case "fix_word":
      return try .from(await s.fix(wrong: try a.required("wrong"), right: try a.required("right"),
                                   applyToLast: try a.bool("apply_to_last") ?? false))
    case "add_word":
      return try .from(await s.add(term: try a.required("term"), heardAs: try a.strings("heard_as"), kind: a.string("kind")))
    case "remove_word":
      return try .from(await s.remove(term: try a.required("term")))
    case "test_correction":
      return try .from(await s.test(text: try a.required("text")))
    case "get_config":
      return try .from(s.getConfig(key: a.string("key")))
    case "set_config":
      guard let value = a.raw["value"] else { throw CLIError(.invalidInput, "missing argument 'value'") }
      return try .from(s.setConfig(key: try a.required("key"), value: ConfigValue(mcp: value)))
    case "list_engines":
      return try .from(await s.engines())
    case "set_engine":
      return try .from(await s.setEngine(try a.required("engine")))
    case "list_microphones":
      return try .from(s.microphones())
    case "set_microphone":
      return try .from(s.setMicrophone(try a.required("microphone")))
    case "transcribe_file":
      return try .from(await s.transcribe(path: try a.required("path"), engine: nil))
    case "prune_history":
      return try .from(await s.prune())
    default:
      throw CLIError(.invalidInput, "unknown tool '\(name)'; call tools/list")
    }
  }
}

/// Typed access to tool arguments, with the error messages agents need to correct a call.
struct Args {
  let raw: [String: Value]

  init(_ raw: [String: Value]) { self.raw = raw }

  func string(_ key: String) -> String? {
    switch raw[key] {
    case .string(let s)?: return s
    case .int(let i)?: return String(i)
    case .double(let d)?: return String(d)
    case .bool(let b)?: return String(b)
    default: return nil
    }
  }

  func required(_ key: String) throws -> String {
    guard let s = string(key), !s.trimmingCharacters(in: .whitespaces).isEmpty else {
      throw CLIError(.invalidInput, "missing argument '\(key)'")
    }
    return s
  }

  func int(_ key: String) throws -> Int? {
    switch raw[key] {
    case nil, .null?: return nil
    case .int(let i)?: return i
    case .double(let d)? where d == d.rounded(): return Int(d)
    case .string(let s)?: if let i = Int(s) { return i }
    default: break
    }
    throw CLIError(.invalidInput, "'\(key)' must be an integer")
  }

  func bool(_ key: String) throws -> Bool? {
    switch raw[key] {
    case nil, .null?: return nil
    case .bool(let b)?: return b
    case .string(let s)? where ["true", "false"].contains(s.lowercased()): return s.lowercased() == "true"
    default: throw CLIError(.invalidInput, "'\(key)' must be true or false")
    }
  }

  func strings(_ key: String) throws -> [String] {
    switch raw[key] {
    case nil, .null?: return []
    case .string(let s)?: return [s]
    case .array(let items)?:
      return try items.map {
        guard case .string(let s) = $0 else { throw CLIError(.invalidInput, "'\(key)' must be a list of strings") }
        return s
      }
    default: throw CLIError(.invalidInput, "'\(key)' must be a list of strings")
    }
  }
}

/// Counts tool calls still running, so the server can finish them after stdin closes.
actor InFlight {
  private var count = 0

  func enter() { count += 1 }
  func leave() { count -= 1 }

  func drain(timeout: TimeInterval) async {
    let deadline = Date().addingTimeInterval(timeout)
    while count > 0, Date() < deadline {
      try? await Task.sleep(nanoseconds: 50_000_000)
    }
  }
}

extension ConfigValue {
  var mcp: Value {
    switch self {
    case .null: .null
    case .bool(let b): .bool(b)
    case .int(let i): .int(Int(i))
    case .double(let d): .double(d)
    case .string(let s): .string(s)
    case .array(let a): .array(a.map(\.mcp))
    case .object(let o): .object(o.mapValues(\.mcp))
    }
  }

  init(mcp: Value) {
    switch mcp {
    case .null: self = .null
    case .bool(let b): self = .bool(b)
    case .int(let i): self = .int(Int64(i))
    case .double(let d): self = .double(d)
    case .string(let s): self = .string(s)
    case .data(let mimeType, let data): self = .string("data:\(mimeType ?? "application/octet-stream");base64,\(data.base64EncodedString())")
    case .array(let a): self = .array(a.map(ConfigValue.init(mcp:)))
    case .object(let o): self = .object(o.mapValues(ConfigValue.init(mcp:)))
    }
  }
}
