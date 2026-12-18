import Foundation
import Testing
@testable import UtterCore

@Suite struct ConfigTests {
    /// The defaults exactly as written in the spec.
    static let specJSON = """
    {
      "hotkey": {"key": "right_option", "mode": "hybrid", "holdThresholdMs": 300},
      "engine": {"active": "parakeet",
        "whisper": {"model": "large-v3-turbo", "language": "en", "usePrompt": true, "promptMaxTerms": 60},
        "parakeet": {"useVocabulary": true},
        "openai": {"baseURL": "", "model": "", "apiKeyFile": "", "sendPrompt": true, "timeoutSeconds": 20}},
      "dictionary": {"enabled": true, "phonetic": true},
      "cleanup": {"enabled": false, "baseURL": "", "model": "", "apiKeyFile": "", "prompt": ""},
      "insert": {"method": "paste", "restoreClipboard": true, "restoreDelayMs": 400},
      "history": {"enabled": true, "databaseURL": "postgres://localhost:5432/utter", "retentionDays": 18, "maxBytes": 10737418240},
      "ui": {"showPill": true, "sounds": false, "launchAtLogin": true},
      "live": {"enabled": true, "typing": true, "preview": true, "intervalMs": 250},
      "audio": {"inputDevice": ""}
    }
    """

    private func message(_ block: () throws -> Void) -> String {
        do {
            try block()
            Issue.record("expected an error")
            return ""
        } catch {
            return error.localizedDescription
        }
    }

    @Test func defaultsMatchSpecExactly() throws {
        let parsed = try ConfigStore.decode(Data(Self.specJSON.utf8))
        #expect(parsed == Config())
        // Same keys and values both ways, nothing extra in the defaults.
        #expect(try ConfigValue.parse(Data(Self.specJSON.utf8)) == Config().tree)
    }

    /// A config written before live dictation existed loads with live on, and the interval is checked.
    @Test func liveDefaultsAndValidation() throws {
        let old = try ConfigStore.decode(Data(#"{"engine": {"active": "parakeet"}, "ui": {"sounds": true}}"#.utf8))
        #expect(old.live == Config.Live())
        #expect(old.live.enabled && old.live.typing && old.live.preview && old.live.intervalMs == 250)
        var c = Config()
        try c.set("live.typing", "false")
        try c.set("live.intervalMs", "500")
        #expect(!c.live.typing && c.live.intervalMs == 500)
        #expect(message { try c.set("live.intervalMs", "10") }.contains("live.intervalMs must be between 50 and 5000"))
        #expect(message { _ = try ConfigStore.decode(Data(#"{"live": {"interval": 100}}"#.utf8)) }.contains("live.intervalMs"))
    }

    @Test func defaultsRoundTrip() throws {
        let data = try ConfigStore.encode(Config())
        #expect(try ConfigStore.decode(data) == Config())
        #expect(throws: Never.self) { try Config().validate() }
    }

    @Test func partialFileKeepsDefaults() throws {
        let c = try ConfigStore.decode(Data(#"{"hotkey": {"key": "ctrl+opt+space"}, "ui": {"sounds": true}}"#.utf8))
        #expect(c.hotkey.key == "ctrl+opt+space")
        #expect(c.hotkey.mode == .hybrid)
        #expect(c.ui.sounds)
        #expect(c.engine == Config().engine)
        #expect(try ConfigStore.decode(Data("{}".utf8)) == Config())
    }

    @Test func unknownKeysRejectedWithHint() {
        let m = message { _ = try ConfigStore.decode(Data(#"{"hotkey": {"keys": "fn"}}"#.utf8)) }
        #expect(m.contains(#"unknown key "hotkey.keys""#), "\(m)")
        #expect(m.contains(#"did you mean "hotkey.key""#), "\(m)")

        let top = message { _ = try ConfigStore.decode(Data(#"{"telemetry": true}"#.utf8)) }
        #expect(top.contains(#"unknown key "telemetry""#), "\(top)")
        #expect(top.contains("valid keys here"), "\(top)")
    }

    @Test func wrongTypesAndChoicesRejected() {
        let m = message { _ = try ConfigStore.decode(Data(#"{"hotkey": {"holdThresholdMs": "300", "mode": "sometimes"}, "ui": 1}"#.utf8)) }
        #expect(m.contains(#"hotkey.holdThresholdMs must be a whole number, got "300""#), "\(m)")
        #expect(m.contains("hotkey.mode must be one of hold, toggle, hybrid"), "\(m)")
        #expect(m.contains("ui must be an object"), "\(m)")

        let syntax = message { _ = try ConfigStore.decode(Data(#"{"hotkey": }"#.utf8)) }
        #expect(syntax.contains("not valid JSON"), "\(syntax)")
    }

    @Test func validation() {
        var c = Config()
        c.engine.active = "openai"
        let m = message { try c.validate() }
        #expect(m.contains("engine.openai.baseURL is empty"), "\(m)")
        #expect(m.contains("engine.openai.model is empty"), "\(m)")

        c.engine.openai.baseURL = "ftp://example"
        c.engine.openai.model = "whisper-1"
        #expect(message { try c.validate() }.contains("http(s) URL"))
        c.engine.openai.baseURL = "https://api.example.com/v1"
        #expect(throws: Never.self) { try c.validate() }

        var h = Config()
        h.hotkey.key = "ctrl+esc"
        #expect(message { try h.validate() }.contains("Esc cancels"))
        h.hotkey.key = "hyper+k"
        #expect(message { try h.validate() }.contains("not a modifier"))
        h.history.databaseURL = "mysql://x"
        h.history.retentionDays = 0
        let all = message { try h.validate() }
        #expect(all.contains("history.databaseURL"), "\(all)")
        #expect(all.contains("history.retentionDays must be between 1"), "\(all)")
    }

    @Test func hotkeyParsing() throws {
        #expect(try HotkeySpec.parse("right_option") == .modifier("right_option"))
        #expect(try HotkeySpec.parse("Opt+Ctrl+Space") == .chord(modifiers: [.control, .option], key: "space"))
        #expect(try HotkeySpec.parse("cmd+shift+f5").description == "cmd+shift+f5")
        #expect(throws: (any Error).self) { try HotkeySpec.parse("space") }
        #expect(throws: (any Error).self) { try HotkeySpec.parse("ctrl+") }
    }

    @Test func dotPathGetSet() throws {
        var c = Config()
        #expect(try c.value(at: "hotkey.key") == .string("right_option"))
        #expect(try c.value(at: "history.maxBytes") == .int(10_737_418_240))
        guard case .object(let engine) = try c.value(at: "engine") else { Issue.record("engine is a section"); return }
        #expect(engine["active"] == .string("parakeet"))

        try c.set("hotkey.key", "ctrl+opt+space")
        try c.set("hotkey.holdThresholdMs", "500")
        try c.set("ui.sounds", "true")
        try c.set("hotkey.mode", to: .string("toggle"))
        try c.set("engine.whisper.promptMaxTerms", to: .int(40))
        try c.set("cleanup", #"{"prompt": "fix punctuation"}"#)
        #expect(c.hotkey.key == "ctrl+opt+space")
        #expect(c.hotkey.holdThresholdMs == 500)
        #expect(c.ui.sounds)
        #expect(c.hotkey.mode == .toggle)
        #expect(c.engine.whisper.promptMaxTerms == 40)
        #expect(c.cleanup.prompt == "fix punctuation")
        #expect(!(c.cleanup.enabled))

        let before = c
        #expect(message { try c.set("hotkey.kee", "fn") }.contains(#"did you mean "hotkey.key""#))
        #expect(message { try c.set("hotkey.holdThresholdMs", "soon") }.contains("whole number"))
        #expect(message { try c.set("hotkey.holdThresholdMs", "1") }.contains("between 50 and 5000"))
        #expect(message { try c.set("engine.active", "openai") }.contains("baseURL is empty"))
        #expect(message { try c.set("ui.sounds", "maybe") }.contains("true or false"))
        #expect(message { try c.set("hotkey.key.x", "fn") }.contains("not a section"))
        #expect(c == before, "a failed set leaves the config unchanged")

        #expect(Config.keys.contains("engine.openai.timeoutSeconds"))
        #expect(Config.keys.count == 36)
    }

    @Test func saveIsAtomicAndPrivate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("utter-config-\(UUID().uuidString)/nested")
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let file = dir.appendingPathComponent("config.json")

        #expect(try ConfigStore.load(from: file) == Config(), "missing file = defaults")
        var c = Config()
        c.hotkey.key = "fn"
        try ConfigStore.save(c, to: file)
        #expect(try ConfigStore.load(from: file) == c)

        let fileMode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        let dirMode = try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int
        #expect(fileMode == 0o600)
        #expect(dirMode == 0o700)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["config.json"], "no temp files left")

        let updated = try ConfigStore.update(at: file) { try $0.set("insert.restoreDelayMs", "250") }
        #expect(updated.insert.restoreDelayMs == 250)
        #expect(try ConfigStore.load(from: file).insert.restoreDelayMs == 250)

        var bad = Config()
        bad.hotkey.holdThresholdMs = 0
        #expect(throws: (any Error).self) { try ConfigStore.save(bad, to: file) }
        #expect(try ConfigStore.load(from: file).insert.restoreDelayMs == 250, "invalid config never written")
    }

    @Test func watcherSurvivesAtomicSaves() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("utter-watch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("config.json")
        try ConfigStore.save(Config(), to: file)

        let received = Locked<[Result<Config, Error>]>([])
        let watcher = ConfigWatcher(url: file, callbackQueue: DispatchQueue(label: "test")) { result in
            received.withLock { $0.append(result) }
        }
        try watcher.start()
        defer { watcher.stop() }

        func waitFor(_ count: Int, _ what: String) {
            let deadline = Date().addingTimeInterval(5)
            while received.withLock({ $0.count }) < count, Date() < deadline { usleep(20_000) }
            #expect(received.withLock { $0.count } == count, "\(what)")
        }

        var c = Config()
        c.hotkey.key = "fn"
        try ConfigStore.save(c, to: file)                       // rename over the file
        waitFor(1, "first atomic save")
        c.hotkey.key = "right_shift"
        try ConfigStore.save(c, to: file)                       // and again: the watch must follow the new inode
        waitFor(2, "second atomic save")
        try Data(#"{"ui": {"sounds": true}}"#.utf8).write(to: file) // in-place write, like `echo > config.json`
        waitFor(3, "in-place write")
        try Data(#"{"ui": {"sound": true}}"#.utf8).write(to: file)
        waitFor(4, "invalid write")
        try ConfigStore.save(Config(), to: file)
        waitFor(5, "back to defaults")

        let r = received.withLock { $0 }
        #expect(try r[0].get().hotkey.key == "fn")
        #expect(try r[1].get().hotkey.key == "right_shift")
        #expect(try r[2].get().ui.sounds)
        #expect(throws: (any Error).self) { try r[3].get() }
        #expect(try r[4].get() == Config())
    }
}

/// A tiny lock box for collecting callback results in tests.
final class Locked<T>: @unchecked Sendable {
    private var value: T
    private let lock = NSLock()
    init(_ value: T) { self.value = value }
    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
