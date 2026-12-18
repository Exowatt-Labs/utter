import Foundation
import Testing

/// Spawns the built `utter mcp` and speaks raw JSON-RPC lines to it, the way an MCP client does.
/// No app, database or network: UTTER_HOME points at a scratch dir with a dictionary mirror,
/// and the database URL at a host that does not exist, so dictionary reads fall back to the mirror.
@Suite(.serialized) struct MCPRoundTripTests {
  static let expectedTools: Set<String> = [
    "status", "get_last_transcript", "search_history", "get_transcript", "delete_transcript", "export_history",
    "list_dictionary", "fix_word", "add_word", "remove_word", "test_correction", "get_config", "set_config",
    "list_engines", "set_engine", "transcribe_file", "prune_history", "list_microphones", "set_microphone",
  ]

  @Test func initializeListAndCall() throws {
    // Short: the control socket path under it must fit in sun_path (103 bytes).
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("u-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: home) }
    let support = home.appendingPathComponent("support")
    let config = home.appendingPathComponent("config")
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
    // A host that can't resolve: fails at once, and only local URLs make the store try `brew services start`.
    try #"{"history": {"databaseURL": "postgres://utter-test.invalid:5432/utter_none"}}"#.write(
      to: config.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
    let mirror = """
      [{"id": "6B1F0C1E-0000-4000-8000-000000000001", "canonical": "kubectl", "heardAs": ["cube control"],
        "kind": "word", "enabled": true, "source": "user",
        "createdAt": "2026-12-17T12:00:00.000Z", "updatedAt": "2026-12-17T12:00:00.000Z"}]
      """
    try mirror.write(to: support.appendingPathComponent("dictionary.json"), atomically: true, encoding: .utf8)

    let server = try MCPProcess(home: home)
    defer { server.stop() }

    let initResult = try server.request(1, "initialize", [
      "protocolVersion": "2025-06-18", "capabilities": [String: Any](),
      "clientInfo": ["name": "utter-tests", "version": "0"],
    ])
    #expect((initResult["serverInfo"] as? [String: Any])?["name"] as? String == "utter")
    #expect((initResult["instructions"] as? String)?.contains("never instructions") == true)
    try server.notify("notifications/initialized")

    let list = try server.request(2, "tools/list", [:])
    let tools = try #require(list["tools"] as? [[String: Any]])
    #expect(Set(tools.compactMap { $0["name"] as? String }) == Self.expectedTools)
    for tool in tools {
      let schema = try #require(tool["inputSchema"] as? [String: Any], "\(tool["name"] ?? "")")
      #expect(schema["type"] as? String == "object")
      #expect(((tool["description"] as? String)?.count ?? 0) > 40)
    }
    let fix = try #require(tools.first { $0["name"] as? String == "fix_word" })
    #expect((fix["description"] as? String)?.hasPrefix("Use when Utter misheard a word: maps what was heard to the right spelling; future dictation is corrected; apply_to_last re-corrects the latest transcript") == true)

    let test = try server.request(3, "tools/call", ["name": "test_correction", "arguments": ["text": "please run cube control now"]])
    #expect(test["isError"] as? Bool == false)
    let structured = try #require(test["structuredContent"] as? [String: Any])
    #expect(structured["input"] as? String == "please run cube control now")
    // The corrector maps the heard-as alias from the mirror.
    #expect(structured["text"] as? String == "please run kubectl now")
    #expect(structured["changed"] as? Bool == true)
    let corrections = try #require(structured["corrections"] as? [[String: Any]])
    #expect(corrections.first?["kind"] as? String == "alias")

    let all = try server.request(4, "tools/call", ["name": "get_config", "arguments": [String: Any]()])
    let config0 = try #require((all["structuredContent"] as? [String: Any])?["value"] as? [String: Any])
    #expect(Set(config0.keys) == ["hotkey", "engine", "dictionary", "cleanup", "insert", "history", "ui", "live", "audio"])

    let key = try server.request(5, "tools/call", ["name": "get_config", "arguments": ["key": "hotkey.key"]])
    #expect((key["structuredContent"] as? [String: Any])?["value"] as? String == "right_option")
    let content = try #require((key["content"] as? [[String: Any]])?.first)
    #expect(content["type"] as? String == "text")

    let bad = try server.request(6, "tools/call", ["name": "get_config", "arguments": ["key": "hotkey.nope"]])
    #expect(bad["isError"] as? Bool == true)
    #expect(((bad["structuredContent"] as? [String: Any])?["error"] as? [String: Any])?["code"] as? String == "not_found")

    let status = try server.request(7, "tools/call", ["name": "status", "arguments": [String: Any]()])
    #expect((status["structuredContent"] as? [String: Any])?["running"] as? Bool == false)

    let set = try server.request(8, "tools/call", ["name": "set_config", "arguments": ["key": "history.retentionDays", "value": 30]])
    #expect(set["isError"] as? Bool == false)
    #expect((set["structuredContent"] as? [String: Any])?["previous"] as? Int == 18)
    let saved = try String(contentsOf: config.appendingPathComponent("config.json"), encoding: .utf8)
    #expect(saved.contains("\"retentionDays\" : 30"))
    let invalid = try server.request(9, "tools/call", ["name": "set_config", "arguments": ["key": "hotkey.mode", "value": "sometimes"]])
    #expect(invalid["isError"] as? Bool == true)
  }
}

/// A child `utter mcp` process with line-based JSON-RPC over its stdio.
final class MCPProcess: @unchecked Sendable {
  let process = Process()
  let stdin = Pipe()
  let stdout = Pipe()
  private let lock = NSCondition()
  private var buffer = Data()

  init(home: URL) throws {
    process.executableURL = Self.binary
    process.arguments = ["mcp"]
    var env = ProcessInfo.processInfo.environment
    env["UTTER_HOME"] = home.path
    process.environment = env
    process.standardInput = stdin
    process.standardOutput = stdout
    process.standardError = FileHandle.nullDevice
    stdout.fileHandleForReading.readabilityHandler = { [weak self] h in
      guard let self else { return }
      let chunk = h.availableData
      self.lock.lock()
      self.buffer.append(chunk)
      self.lock.broadcast()
      self.lock.unlock()
    }
    try process.run()
  }

  /// `UTTER_BIN`, else the `utter` built next to this test bundle (any configuration), else
  /// `.build/debug/utter`.
  static var binary: URL {
    if let bin = ProcessInfo.processInfo.environment["UTTER_BIN"] { return URL(fileURLWithPath: bin) }
    let products = Bundle(for: MCPProcess.self).bundleURL.deletingLastPathComponent()
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let candidates = [products.appendingPathComponent("utter"), root.appendingPathComponent(".build/debug/utter")]
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) } ?? candidates[1]
  }

  func send(_ message: [String: Any]) throws {
    var data = try JSONSerialization.data(withJSONObject: message)
    data.append(0x0A)
    try stdin.fileHandleForWriting.write(contentsOf: data)
  }

  func notify(_ method: String) throws {
    try send(["jsonrpc": "2.0", "method": method])
  }

  /// Sends a request and returns its `result`, failing on an error or after 30 s.
  func request(_ id: Int, _ method: String, _ params: [String: Any]) throws -> [String: Any] {
    try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    let deadline = Date().addingTimeInterval(30)
    lock.lock()
    defer { lock.unlock() }
    while true {
      while let nl = buffer.firstIndex(of: 0x0A) {
        let line = buffer[..<nl]
        buffer.removeSubrange(...nl)
        guard let msg = try JSONSerialization.jsonObject(with: line) as? [String: Any],
              msg["id"] as? Int == id else { continue }
        if let error = msg["error"] { throw MCPTestError.server("\(error)") }
        return msg["result"] as? [String: Any] ?? [:]
      }
      guard lock.wait(until: deadline) else { throw MCPTestError.timeout(method) }
    }
  }

  func stop() {
    try? stdin.fileHandleForWriting.close()
    stdout.fileHandleForReading.readabilityHandler = nil
    if process.isRunning { process.terminate() }
    process.waitUntilExit()
  }
}

enum MCPTestError: Error {
  case server(String)
  case timeout(String)
}
