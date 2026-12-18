import Foundation
import Testing
@testable import UtterCore

/// Live dictation end to end with a real engine, in real time: clips from a manifest are joined
/// into one ~30 s recording that "arrives" at 16 kHz while the live loop runs, a fake typer notes
/// when each piece would be typed, and key-up comes when the audio ends. Skipped unless set:
///   UTTER_LIVE_MANIFEST        JSON array of {id, ref, wav} clips (16 kHz mono WAV)
///   UTTER_PARAKEET_MODELS_DIR  dir holding parakeet-tdt-0.6b-v3/ (default: Utter's models dir)
///   UTTER_LIVE_ENGINE          engine id (default parakeet)
///   UTTER_LIVE_SECONDS         length of the joined recording (default 30)
///   UTTER_SMOKE_TERMS          optional comma-separated dictionary terms
///   UTTER_LIVE_REPORT          optional path for a JSON report
@Suite(.serialized) struct LiveHarnessTests {
    static let env = ProcessInfo.processInfo.environment

    /// Samples that exist only once their time has come.
    final class Realtime: LiveAudioSource, @unchecked Sendable {
        let all: [Float]
        let t0: Double
        /// Simulated time instead of the clock (UTTER_LIVE_FAST).
        var simulated: Int?
        init(_ all: [Float], t0: Double) { self.all = all; self.t0 = t0 }
        var sampleCount: Int { min(all.count, simulated ?? Int((ProcessInfo.processInfo.systemUptime - t0) * 16_000)) }
        func samples(_ range: Range<Int>) -> [Float] { Array(all[range.clamped(to: 0..<sampleCount)]) }
    }

    final class Typer: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var pieces: [(at: Double, commit: LiveTranscriber.Commit)] = []
        private(set) var firstPreview: Double?
        func type(_ c: LiveTranscriber.Commit) { lock.withLock { pieces.append((ProcessInfo.processInfo.systemUptime, c)) } }
        func preview(_ text: String) { lock.withLock { if firstPreview == nil, !text.isEmpty { firstPreview = ProcessInfo.processInfo.systemUptime } } }
    }

    struct Clip: Decodable { let id: String; let ref: String; let wav: String }

    @Test(.enabled(if: env["UTTER_LIVE_MANIFEST"] != nil))
    func liveRealtime() async throws {
        let clips = try JSONDecoder().decode([Clip].self, from: Data(contentsOf: URL(fileURLWithPath: Self.env["UTTER_LIVE_MANIFEST"]!)))
        let seconds = Double(Self.env["UTTER_LIVE_SECONDS"] ?? "30") ?? 30
        // One clip per sentence in manifest order, the voice rotating (ids are "<voice>-<n>").
        var sentences: [String] = [], byRef: [String: [Clip]] = [:]
        for c in clips {
            if byRef[c.ref] == nil { sentences.append(c.ref) }
            byRef[c.ref, default: []].append(c)
        }
        let voices = Array(Set(clips.map { $0.id.split(separator: "-").first.map(String.init) ?? "" })).sorted()
        var audio: [Float] = [], refs: [String] = []
        for (k, ref) in sentences.enumerated() where Double(audio.count) / 16_000 < seconds {
            let options = byRef[ref]!
            let clip = options.first { $0.id.hasPrefix(voices[k % voices.count] + "-") } ?? options[0]
            audio += try AudioBuffer16k(contentsOf: URL(fileURLWithPath: clip.wav)).samples
            refs.append(ref)
        }
        if Self.env["UTTER_LIVE_TRIM_TAIL"] != nil, let last = audio.lastIndex(where: { abs($0) > 0.01 }) {
            // Key-up right as the last word ends: no pause for the last pass to have heard.
            audio = Array(audio.prefix(last + 800))
        }
        let reference = refs.joined(separator: " ")
        let terms = (Self.env["UTTER_SMOKE_TERMS"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let dictionary = terms.map { DictionaryTerm(canonical: $0, kind: $0.hasPrefix("/") ? .command : .word, source: "user") }
        let corrector = Corrector(terms: dictionary)
        let hints = PromptBuilder.hints(for: dictionary, maxTerms: 60)

        var config = Config()
        config.engine.active = Self.env["UTTER_LIVE_ENGINE"] ?? "parakeet"
        let models = Self.env["UTTER_PARAKEET_MODELS_DIR"].map { URL(fileURLWithPath: $0) } ?? Paths.modelsDir
        let registry = EngineRegistry(config: config, modelsDir: models)
        try await registry.prepare()
        let engine = try await registry.engine()
        _ = try await engine.transcribe(AudioBuffer16k(samples: Array(audio.prefix(32_000))), prompt: hints)   // warm

        // The old path: one pass over the whole recording after key-up.
        var t = ProcessInfo.processInfo.systemUptime
        let oneShot = corrector.correct(try await engine.transcribe(AudioBuffer16k(samples: audio), prompt: hints)).text
        let oneShotMs = (ProcessInfo.processInfo.systemUptime - t) * 1000

        // Live.
        let typer = Typer()
        t = ProcessInfo.processInfo.systemUptime
        let source = Realtime(audio, t0: t)
        var settings = LiveTranscriber.Settings(intervalMs: 250)
        if let v = Self.env["UTTER_LIVE_EDGE"].flatMap(Double.init) { settings.edge = v }
        if let v = Self.env["UTTER_LIVE_PAUSE"].flatMap(Double.init) { settings.pause = v }
        if let v = Self.env["UTTER_LIVE_CONTEXT"].flatMap(Double.init) { settings.context = v }
        if let v = Self.env["UTTER_LIVE_START_PAUSE"].flatMap(Double.init) { settings.startPause = v }
        let fast = Self.env["UTTER_LIVE_FAST"] != nil
        let start = t
        let simulatedClock: @Sendable () -> Double = { Double(source.sampleCount) / 16_000 + start }
        let realClock: @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }
        let live = LiveTranscriber(engine: engine, hints: hints, corrector: corrector, source: source,
                                   settings: settings, now: fast ? simulatedClock : realClock,
                                   onCommit: { typer.type($0) }, onPreview: { typer.preview($0) })
        if Self.env["UTTER_LIVE_TRACE"] != nil { await live.setTrace { print("[live] \($0)") } }
        let duration = Double(audio.count) / 16_000
        if fast {
            // Passes every 250 ms of audio time, as if each took no time; latencies are not real.
            var n = 4_000
            while n < audio.count {
                source.simulated = n
                try await live.step(end: n, final: false)
                n += 4_000
            }
            source.simulated = audio.count
        } else {
            await live.start()
            try await Task.sleep(nanoseconds: UInt64(duration * 1e9))
            while source.sampleCount < audio.count { try await Task.sleep(nanoseconds: 1_000_000) }
        }
        let keyUp = ProcessInfo.processInfo.systemUptime
        let result = try await live.finish(audio: audio)
        let returned = ProcessInfo.processInfo.systemUptime

        let pieces = typer.pieces
        let onset = Double(audio.firstIndex { abs($0) > 0.01 } ?? 0) / 16_000
        let firstWord = (pieces.first.map { $0.at - t } ?? .nan) - onset
        let firstPreview = (typer.firstPreview.map { $0 - t } ?? .nan) - onset
        let live_ = pieces.filter { !$0.commit.final }
        let gaps = zip(live_.dropFirst(), live_).map { ($0.at - $1.at) * 1000 }.sorted()
        let finalAt = pieces.last(where: { $0.commit.final }).map { ($0.at - keyUp) * 1000 }
        let beforeKeyUp = live_.map(\.commit.text).joined(separator: " ")
        let liveWER = Self.wer(reference, result.finalText), oneShotWER = Self.wer(reference, oneShot)

        let report: [String: Any] = [
            "engine": engine.id, "audioSeconds": duration, "passes": result.passes, "engineMs": result.engineMs,
            "timeToFirstWordMs": Int(firstWord * 1000), "timeToFirstPreviewMs": Int(firstPreview * 1000),
            "commitsBeforeKeyUp": live_.count,
            "commitGapMedianMs": gaps.isEmpty ? -1 : Int(gaps[gaps.count / 2]),
            "commitGapP90Ms": gaps.isEmpty ? -1 : Int(gaps[Int(Double(gaps.count) * 0.9)]),
            "wordsTypedBeforeKeyUp": LiveText.words(beforeKeyUp).count, "wordsTotal": LiveText.words(result.finalText).count,
            "keyUpToFinalPieceMs": finalAt.map { Int($0) } ?? -1, "keyUpToFinishReturnMs": Int((returned - keyUp) * 1000),
            "finalPassMs": result.finalPassMs, "werLive": liveWER, "werOneShot": oneShotWER, "oneShotMs": Int(oneShotMs),
            "reference": reference, "live": result.finalText, "oneShot": oneShot,
        ]
        let json = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: json, as: UTF8.self))
        if let path = Self.env["UTTER_LIVE_REPORT"] { try json.write(to: URL(fileURLWithPath: path)) }
        #expect(liveWER < oneShotWER + 0.10)
        #expect(finalAt != nil)
    }

    /// What one pass costs by window length, with and without dictionary terms (UTTER_LIVE_PASS_COST).
    @Test(.enabled(if: env["UTTER_LIVE_MANIFEST"] != nil && env["UTTER_LIVE_PASS_COST"] != nil))
    func passCost() async throws {
        let clips = try JSONDecoder().decode([Clip].self, from: Data(contentsOf: URL(fileURLWithPath: Self.env["UTTER_LIVE_MANIFEST"]!)))
        var audio: [Float] = []
        for c in clips.prefix(8) { audio += try AudioBuffer16k(contentsOf: URL(fileURLWithPath: c.wav)).samples }
        let terms = (Self.env["UTTER_SMOKE_TERMS"] ?? "").split(separator: ",").map(String.init)
        let models = Self.env["UTTER_PARAKEET_MODELS_DIR"].map { URL(fileURLWithPath: $0) } ?? Paths.modelsDir
        var config = Config()
        config.engine.active = Self.env["UTTER_LIVE_ENGINE"] ?? "parakeet"
        let registry = EngineRegistry(config: config, modelsDir: models)
        try await registry.prepare()
        let engine = try await registry.engine() as! any TimedSTTEngine
        for hints in [PromptHints.none, PromptHints(terms: terms, text: "")] {
            _ = try await engine.transcribeTimed(AudioBuffer16k(samples: Array(audio.prefix(32_000))), prompt: hints)
            for seconds in [0.5, 1, 2, 3, 4, 6, 8, 12] {
                let window = AudioBuffer16k(samples: Array(audio[16_000..<(16_000 + Int(seconds * 16_000))]))
                var times: [Double] = []
                for _ in 0..<5 {
                    let t = ProcessInfo.processInfo.systemUptime
                    _ = try await engine.transcribeTimed(window, prompt: hints)
                    times.append((ProcessInfo.processInfo.systemUptime - t) * 1000)
                }
                print(String(format: "[cost] %@ terms %2d  %4.1f s window: median %.0f ms", engine.id, hints.terms.count, seconds, times.sorted()[2]))
            }
        }
    }

    /// WER with the benchmark's normalisation (bench/score.py): lower case, punctuation out,
    /// "forward slash" -> "slash", "/x" -> "slash x", hyphens split, um/uh dropped, number words
    /// up to twelve as digits, mister -> mr.
    static func wer(_ ref: String, _ hyp: String) -> Double {
        let r = norm(ref), h = norm(hyp)
        var d = Array(0...h.count)
        for (i, x) in r.enumerated() {
            var p = d[0]
            d[0] = i + 1
            for (j, y) in h.enumerated() {
                let cur = d[j + 1]
                d[j + 1] = min(d[j + 1] + 1, d[j] + 1, p + (x == y ? 0 : 1))
                p = cur
            }
        }
        return Double(d[h.count]) / Double(max(r.count, 1))
    }

    static let numbers = ["zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6",
                          "seven": "7", "eight": "8", "nine": "9", "ten": "10", "eleven": "11", "twelve": "12", "mister": "mr"]

    static func norm(_ s: String) -> [String] {
        var t = s.lowercased().replacingOccurrences(of: "forward slash", with: "slash")
            .replacingOccurrences(of: "/", with: " slash ").replacingOccurrences(of: "-", with: " ")
        t = t.replacingOccurrences(of: #"[^\w' ]+"#, with: " ", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\b(um|uh)\b"#, with: " ", options: .regularExpression)
        return t.split(separator: " ").map { numbers[String($0)] ?? String($0) }
    }
}
