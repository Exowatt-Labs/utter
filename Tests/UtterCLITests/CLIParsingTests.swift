import ArgumentParser
import Foundation
import Testing
import UtterCore
@testable import utter

@Suite struct CLIParsingTests {
  @Test func dictFixParsesWordsAndLast() throws {
    let cmd = try UtterCLI.parseAsRoot(["dict", "fix", "cube control", "kubectl", "--last", "--json"])
    let fix = try #require(cmd as? DictFix)
    #expect(fix.wrong == "cube control")
    #expect(fix.right == "kubectl")
    #expect(fix.last)
    #expect(fix.output.json)
  }

  @Test func everyLeafCommandAcceptsJSON() throws {
    let calls: [[String]] = [
      ["status"], ["start"], ["stop"], ["toggle"], ["cancel"], ["dictate", "a.wav"], ["last"],
      ["history", "list"], ["history", "search", "hello"], ["history", "get", "x"], ["history", "delete", "x"],
      ["history", "export"], ["dict", "list"], ["dict", "add", "w"], ["dict", "fix", "a", "b"],
      ["dict", "remove", "w"], ["dict", "test", "t"], ["dict", "import", "f.json"], ["dict", "export"],
      ["config", "get"], ["config", "set", "k", "v"], ["config", "list"], ["config", "path"], ["config", "edit"],
      ["engine", "list"], ["engine", "use", "whisper"], ["engine", "download"], ["engine", "prepare"],
      ["transcribe", "a.wav"], ["db", "status"], ["db", "prune"], ["db", "backup"], ["db", "migrate"],
      ["doctor"], ["version"],
    ]
    for args in calls {
      let cmd = try UtterCLI.parseAsRoot(args + ["--json"])
      let json = try #require(cmd as? any UtterCommand, "\(args) is not an UtterCommand")
      #expect(json.output.json, "\(args)")
    }
  }

  @Test func historyFiltersAndSearchWords() throws {
    let cmd = try UtterCLI.parseAsRoot(["history", "search", "deploy", "the", "app", "--since", "7d", "--app", "Slack", "--limit", "5"])
    let s = try #require(cmd as? HistorySearch)
    #expect(s.query == ["deploy", "the", "app"])
    #expect(s.filters.since == "7d")
    #expect(s.filters.app == "Slack")
    #expect(s.filters.limit == 5)
  }

  @Test func dictAddRepeatsHeardAs() throws {
    let cmd = try UtterCLI.parseAsRoot(["dict", "add", "/deploy", "--heard-as", "slash deploy", "--heard-as", "deploy it", "--kind", "command"])
    let add = try #require(cmd as? DictAdd)
    #expect(add.heardAs == ["slash deploy", "deploy it"])
    #expect(add.kind == "command")
  }

  @Test func transcribeTakesEngineAndDoctorTakesFix() throws {
    let t = try #require(try UtterCLI.parseAsRoot(["transcribe", "clip.wav", "--engine", "parakeet"]) as? Transcribe)
    #expect(t.wav == "clip.wav" && t.engine == "parakeet")
    let d = try #require(try UtterCLI.parseAsRoot(["doctor", "--fix"]) as? Doctor)
    #expect(d.fix)
  }

  @Test func missingArgumentsAreUsageErrors() {
    #expect(throws: (any Error).self) { try UtterCLI.parseAsRoot(["dict", "fix", "only-one"]) }
    #expect(throws: (any Error).self) { try UtterCLI.parseAsRoot(["history", "get"]) }
    #expect(UtterCLI.exitCode(for: ValidationError("x")).rawValue == 64)
  }
}

@Suite struct TimeParserTests {
  let now = ISO8601DateFormatter().date(from: "2026-12-17T23:30:00Z")!  // 6:30 PM Eastern

  @Test func relativeAges() throws {
    #expect(try TimeParser.parse("24h", now: now) == now.addingTimeInterval(-86400))
    #expect(try TimeParser.parse("30m", now: now) == now.addingTimeInterval(-1800))
    #expect(try TimeParser.parse("7d", now: now) == now.addingTimeInterval(-7 * 86400))
  }

  @Test func bareDatesAndTodayAreEastern() throws {
    let midnightET = ISO8601DateFormatter().date(from: "2026-12-17T05:00:00Z")!
    #expect(try TimeParser.parse("2026-12-17", now: now) == midnightET)
    #expect(try TimeParser.parse("today", now: now) == midnightET)
    #expect(try TimeParser.parse("yesterday", now: now) == midnightET.addingTimeInterval(-86400))
    #expect(try TimeParser.parse("2026-12-17T09:30", now: now) == ISO8601DateFormatter().date(from: "2026-12-17T14:30:00Z")!)
    #expect(try TimeParser.parse("2026-12-17T09:30:00-05:00", now: now) == ISO8601DateFormatter().date(from: "2026-12-17T14:30:00Z")!)
  }

  @Test func garbageIsInvalidInput() {
    #expect(throws: CLIError.self) { try TimeParser.parse("last tuesday-ish") }
  }
}

/// The CLIError code `body` throws, nil when it does not throw one.
func code(_ body: () throws -> Any) -> CLIError.Code? {
  do {
    _ = try body()
    return nil
  } catch {
    return CLIError.wrap(error).code
  }
}

@Suite struct ConfigKeyTests {
  @Test func dottedKeysAndUnknownKeys() throws {
    #expect(try UtterService.value(Config(), "hotkey.key") == .string("right_option"))
    #expect(try UtterService.value(Config(), "history.retentionDays") == .int(18))
    #expect(code { try UtterService.value(Config(), "hotkey.nope") } == .notFound)
    #expect(code { try UtterService.value(Config(), "nope") } == .notFound)
  }

  @Test func hintsFollowEachEnginesSwitch() {
    var c = Config()
    c.engine.whisper.usePrompt = false
    c.engine.parakeet.useVocabulary = true
    c.engine.openai.sendPrompt = false
    #expect(!UtterService.wantsHints("whisper", c))
    #expect(UtterService.wantsHints("parakeet", c))
    #expect(!UtterService.wantsHints("openai", c))
  }
}

@Suite struct JSONShapeTests {
  func object(_ value: some Encodable) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(JSON.string(value).utf8)) as? [String: Any])
  }

  let transcript = Transcript(
    id: UUID(uuidString: "3F2A1C9E-0000-4000-8000-000000000001")!,
    createdAt: ISO8601DateFormatter().date(from: "2026-12-17T23:40:12Z")!,
    rawText: "run cube control", finalText: "run kubectl",
    corrections: [Correction(from: "cube control", to: "kubectl", kind: .alias)],
    engine: "whisper", model: "large-v3-turbo", audioMs: 1200, latencyMs: 640, appBundleId: "com.example.editor", appName: "Editor")

  @Test func transcriptPageShapeAndEasternDates() throws {
    let o = try object(TranscriptPage(transcripts: [transcript], nextCursor: "abc"))
    #expect(Set(o.keys) == ["transcripts", "nextCursor"])
    let t = try #require((o["transcripts"] as? [[String: Any]])?.first)
    #expect(Set(t.keys) == ["id", "createdAt", "rawText", "finalText", "corrections", "engine", "model", "audioMs", "latencyMs", "appBundleId", "appName"])
    #expect(t["createdAt"] as? String == "2026-12-17T18:40:12-05:00")
    let c = try #require((t["corrections"] as? [[String: Any]])?.first)
    #expect(c["kind"] as? String == "alias")
  }

  @Test func errorBodyShape() throws {
    let o = try object(ErrorBody(error: .init(code: "app_not_running", message: CLIError.appNotRunningMessage)))
    let e = try #require(o["error"] as? [String: Any])
    #expect(e["code"] as? String == "app_not_running")
    #expect((e["message"] as? String)?.contains("open -a Utter") == true)
  }

  @Test func resultShapes() throws {
    #expect(Set(try object(StatusResult(running: false, status: nil, hint: "h")).keys) == ["running", "hint"])
    let fix = FixResult(wrong: "cube control", right: "kubectl", term: DictionaryTerm(canonical: "kubectl", heardAs: ["cube control"]), lastTranscript: nil, appReloaded: false)
    #expect(Set(try object(fix).keys) == ["wrong", "right", "term", "appReloaded"])
    let corr = CorrectionResult(input: "a", text: "b", changed: true, corrections: [], dictionaryEnabled: true, terms: 1)
    #expect(Set(try object(corr).keys) == ["input", "text", "changed", "corrections", "dictionaryEnabled", "terms"])
    #expect(Set(try object(ConfigEntry(key: "hotkey.key", value: .string("fn"))).keys) == ["key", "value"])
  }

  @Test func exitCodesAreDistinct() {
    let codes: [CLIError.Code: Int32] = [.failed: 1, .notFound: 2, .appNotRunning: 3, .databaseUnavailable: 4, .modelMissing: 5, .invalidInput: 64, .invalidConfig: 65]
    for (code, exit) in codes { #expect(CLIError(code, "").exitCode == exit) }
  }

  @Test func coreErrorsMapToCodes() {
    #expect(CLIError.wrap(UtterError.databaseUnavailable("down")).code == .databaseUnavailable)
    #expect(CLIError.wrap(UtterError.invalidConfig("bad")).code == .invalidConfig)
    #expect(CLIError.wrap(ControlClient.ClientError.appNotRunning("/x")).message == CLIError.appNotRunningMessage)
  }
}
