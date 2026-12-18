import FluidAudio
import Foundation
import Testing
@testable import UtterCore

/// Audio of a steady tone (never silent), recording which ranges each pass read.
private final class ToneSource: LiveAudioSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _count: Int
    private var _ranges: [Range<Int>] = []
    var quietFrom: Int?

    init(seconds: Double = 0) { _count = Int(seconds * 16_000) }

    var sampleCount: Int { lock.withLock { _count } }
    var ranges: [Range<Int>] { lock.withLock { _ranges } }
    var lastRange: Range<Int> { lock.withLock { _ranges.last ?? 0..<0 } }
    func grow(to seconds: Double) { lock.withLock { _count = Int(seconds * 16_000) } }

    func samples(_ range: Range<Int>) -> [Float] {
        let r = range.clamped(to: 0..<sampleCount)
        lock.withLock { _ranges.append(r) }
        let q = quietFrom
        return r.map { i in (q.map { i >= $0 } ?? false) ? 0 : (i % 2 == 0 ? 0.2 : -0.2) }
    }
}

/// Replies with the next scripted hypothesis on every call, no timings.
private final class ScriptedEngine: STTEngine, @unchecked Sendable {
    let id = "scripted"
    private let lock = NSLock()
    private var replies: [String]
    init(_ replies: [String]) { self.replies = replies }
    func prepare() async throws {}
    func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> String {
        lock.withLock { replies.isEmpty ? "" : replies.removeFirst() }
    }
}

/// A timed engine over a fixed script of spoken words (absolute seconds): a pass hears every word
/// that ends inside its window, and a word cut off by the window's end as its first half.
private final class TimelineEngine: TimedSTTEngine, @unchecked Sendable {
    let id = "timeline"
    let words: [TimedWord]
    let source: ToneSource
    private let lock = NSLock()
    private var _windows: [Double] = []
    var windows: [Double] { lock.withLock { _windows } }

    init(_ text: String, wordSeconds: Double = 0.4, gap: Double = 0.1, source: ToneSource) {
        var t = 0.3
        words = text.split(separator: " ").map { w in
            defer { t += wordSeconds + gap }
            return TimedWord(text: String(w), start: t, end: t + wordSeconds)
        }
        self.source = source
    }

    func prepare() async throws {}

    func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> String {
        try await transcribeTimed(audio, prompt: prompt).text
    }

    func transcribeTimed(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> TimedTranscription {
        // The pass reads a span and transcribes its tail: the window ends where the span does.
        let range = source.lastRange
        let end = Double(range.upperBound) / 16_000, start = end - Double(audio.samples.count) / 16_000
        lock.withLock { _windows.append(end - start) }
        var heard: [TimedWord] = []
        for w in words where w.end > start && w.start < end {
            if w.end <= end {
                heard.append(TimedWord(text: w.text, start: max(0, w.start - start), end: w.end - start))
            } else if end - w.start > 0.1 {
                heard.append(TimedWord(text: String(w.text.prefix(max(1, w.text.count / 2))), start: w.start - start, end: end - start))
            }
        }
        return TimedTranscription(text: heard.map(\.text).joined(separator: " "), words: heard)
    }
}

private final class Commits: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [LiveTranscriber.Commit] = []
    var all: [LiveTranscriber.Commit] { lock.withLock { _all } }
    var texts: [String] { all.map(\.text) }
    func add(_ c: LiveTranscriber.Commit) { lock.withLock { _all.append(c) } }
}

private func transcriber(_ engine: any STTEngine, _ source: any LiveAudioSource, corrector: Corrector? = nil,
                         _ commits: Commits) -> LiveTranscriber {
    LiveTranscriber(engine: engine, corrector: corrector, source: source, onCommit: { commits.add($0) })
}

@Suite struct LiveAgreementTests {
    @Test func commitsWordsTwoPassesAgreeOnAndHoldsTheLastOne() async throws {
        let engine = ScriptedEngine(["hello", "hello world", "hello world this", "hello world this is",
                                     "hello world this is a test"])
        let source = ToneSource(seconds: 5)
        let commits = Commits()
        let live = transcriber(engine, source, commits)
        try await live.step(end: 8_000, final: false)
        #expect(commits.texts.isEmpty)                     // one pass agrees with nothing
        try await live.step(end: 16_000, final: false)
        #expect(commits.texts == ["hello"])                // "world" is the last word: held
        try await live.step(end: 24_000, final: false)
        try await live.step(end: 32_000, final: false)
        #expect(commits.texts == ["hello", "world", "this"])
        let r = try await live.finish(audio: nil)
        #expect(commits.texts == ["hello", "world", "this", "is a test"])
        #expect(commits.all.last?.final == true)
        #expect(commits.all.map(\.separator) == ["", " ", " ", " "])
        #expect(r.finalText == "hello world this is a test")
        #expect(r.rawText == "hello world this is a test")
        #expect(r.passes == 5)
    }

    @Test func aWordThatChangesBetweenPassesWaits() async throws {
        let engine = ScriptedEngine(["the quick", "the quack brown", "the quack brown fox jumps", "the quack brown fox jumps"])
        let commits = Commits()
        let live = transcriber(engine, ToneSource(seconds: 4), commits)
        try await live.step(end: 16_000, final: false)
        try await live.step(end: 24_000, final: false)
        #expect(commits.texts == ["the"])
        try await live.step(end: 32_000, final: false)
        #expect(commits.texts == ["the", "quack brown"])
        _ = try await live.finish(audio: nil)
        #expect(commits.texts == ["the", "quack brown", "fox jumps"])
    }

    @Test func committedTextIsNeverTakenBack() async throws {
        let engine = ScriptedEngine(["we ship it", "we ship it now", "they shipped it now and then", "they shipped it now and then"])
        let commits = Commits()
        let live = transcriber(engine, ToneSource(seconds: 4), commits)
        try await live.step(end: 16_000, final: false)
        try await live.step(end: 24_000, final: false)
        #expect(commits.texts == ["we ship it"])
        try await live.step(end: 32_000, final: false)
        let r = try await live.finish(audio: nil)
        #expect(r.finalText.hasPrefix("we ship it"))
        #expect(r.finalText == "we ship it now and then")
    }

    @Test func aPauseCommitsTheLastWordToo() async throws {
        let engine = ScriptedEngine(["one two three", "one two three"])
        let source = ToneSource(seconds: 3)
        source.quietFrom = 16_000                        // silent after 1 s
        let commits = Commits()
        let live = transcriber(engine, source, commits)
        try await live.step(end: 48_000, final: false)
        try await live.step(end: 48_000, final: false)
        #expect(commits.texts == ["one two three"])
    }

    @Test func capitalizesAfterACommittedSentenceEnd() async throws {
        let engine = ScriptedEngine(["it works.", "it works. and", "it works. and then"])
        let commits = Commits()
        let live = transcriber(engine, ToneSource(seconds: 3), commits)
        try await live.step(end: 16_000, final: false)
        try await live.step(end: 24_000, final: false)
        #expect(commits.texts == ["it works."])
        let r = try await live.finish(audio: nil)
        #expect(r.finalText == "it works. And then")
    }

    @Test func silenceIsNoSpeech() async throws {
        let source = ToneSource(seconds: 2)
        source.quietFrom = 0
        let live = transcriber(ScriptedEngine(["Thank you."]), source, Commits())
        await #expect(throws: DictationError.noSpeech) { try await live.finish(audio: nil) }
    }

    @Test func cancelStopsCommits() async throws {
        let engine = ScriptedEngine(["a b c", "a b c d", "a b c d e"])
        let commits = Commits()
        let live = transcriber(engine, ToneSource(seconds: 3), commits)
        try await live.step(end: 16_000, final: false)
        await live.cancel()
        try await live.step(end: 24_000, final: false)
        #expect(commits.texts.isEmpty)
    }
}

@Suite struct LiveDictionaryTests {
    static let corrector = Corrector(terms: [
        DictionaryTerm(canonical: "/use-subs", kind: .command, source: "user"),
        DictionaryTerm(canonical: "Exaline", heardAs: ["exa lean"], source: "user"),
    ])

    @Test func slashCommandSplitAcrossPassesStillBecomesTheCommand() async throws {
        let engine = ScriptedEngine(["please run slash", "please run slash use", "please run slash use subs",
                                     "please run slash use subs and", "please run slash use subs and report", "please run slash use subs and report"])
        let commits = Commits()
        let live = transcriber(engine, ToneSource(seconds: 6), corrector: Self.corrector, commits)
        for end in stride(from: 16_000, through: 80_000, by: 16_000) { try await live.step(end: end, final: false) }
        #expect(!commits.texts.contains { $0.contains("slash") })
        let r = try await live.finish(audio: nil)
        #expect(r.finalText == "please run /use-subs and report")
        #expect(r.rawText == "please run slash use subs and report")
        #expect(r.corrections.contains { $0.to == "/use-subs" })
    }

    @Test func aliasHeardAcrossTheCommitBoundaryIsFixed() async throws {
        let engine = ScriptedEngine(["open the exa", "open the exa lean", "open the exa lean site now", "open the exa lean site now"])
        let commits = Commits()
        let live = transcriber(engine, ToneSource(seconds: 4), corrector: Self.corrector, commits)
        for end in [16_000, 24_000, 32_000] { try await live.step(end: end, final: false) }
        let r = try await live.finish(audio: nil)
        #expect(r.finalText == "open the Exaline site now")
    }
}

@Suite struct LiveTimingTests {
    static let script = (1...150).map { "w\($0)" }.joined(separator: " ")

    /// 75 s of speech in 250 ms steps: every pass stays short, the text is complete and in order.
    @Test func cutFollowsCommittedWordsSoPassesStayShort() async throws {
        let source = ToneSource()
        let engine = TimelineEngine(Self.script, source: source)
        let commits = Commits()
        let live = transcriber(engine, source, commits)
        var t = 0.25
        let total = engine.words.last!.end + 0.3
        while t < total {
            source.grow(to: t)
            try await live.step(end: source.sampleCount, final: false)
            t += 0.25
        }
        source.grow(to: total)
        let r = try await live.finish(audio: nil)
        #expect(r.finalText == Self.script)
        // A pass covers the uncommitted words plus at most 1.5 s of context here (no pauses).
        #expect(engine.windows.max()! < 4)
        #expect(engine.windows.count == r.passes)
        // Committed as it went, not at the end.
        #expect(commits.all.filter { !$0.final }.count > 50)
        #expect(LiveText.words(commits.all.last!.text).count <= 3)
    }

    @Test func longUnsettledSpeechIsCommittedByForce() async throws {
        // The engine never agrees with itself: every pass spells the last words differently.
        final class Flaky: TimedSTTEngine, @unchecked Sendable {
            let id = "flaky"
            let source: ToneSource
            var n = 0
            var longest = 0
            init(_ s: ToneSource) { source = s }
            func prepare() async throws {}
            func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> String { "" }
            func transcribeTimed(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> TimedTranscription {
                n += 1
                longest = max(longest, audio.samples.count)
                let len = Double(audio.samples.count) / 16_000
                let words = stride(from: 0.0, to: len - 0.5, by: 0.5).map { TimedWord(text: "v\(n)x\(Int($0 * 10))", start: $0, end: $0 + 0.4) }
                return TimedTranscription(text: "", words: words)
            }
        }
        let source = ToneSource()
        let engine = Flaky(source)
        let commits = Commits()
        let live = transcriber(engine, source, commits)
        for step in 1...120 {
            source.grow(to: Double(step) * 0.25)
            try await live.step(end: source.sampleCount, final: false)
        }
        #expect(!commits.texts.isEmpty)
        // At most 12 s uncommitted plus 1.5 s of context.
        #expect(Double(engine.longest) / 16_000 <= 13.6)
    }

    @Test func tailIsFinishedOnKeyUp() async throws {
        let source = ToneSource()
        let engine = TimelineEngine("alpha beta gamma delta epsilon", source: source)
        let commits = Commits()
        let live = transcriber(engine, source, commits)
        for t in stride(from: 0.25, through: 2.0, by: 0.25) {
            source.grow(to: t)
            try await live.step(end: source.sampleCount, final: false)
        }
        let before = commits.texts.joined(separator: " ")
        #expect(!before.isEmpty && before != "alpha beta gamma delta epsilon")
        source.grow(to: 3.0)
        let r = try await live.finish(audio: nil)
        #expect(r.finalText == "alpha beta gamma delta epsilon")
        #expect(commits.all.last?.final == true)
        // The final pass covered only the uncommitted tail plus context.
        #expect(engine.windows.last! < 3.1)
    }

    /// Key-up after a pause: the last pass already heard everything, so no pass runs.
    @Test func releaseAfterAPauseNeedsNoPass() async throws {
        let source = ToneSource()
        let engine = TimelineEngine("one two three", source: source)
        source.quietFrom = Int(1.8 * 16_000)                // speech ends at 1.7 s
        let commits = Commits()
        let live = transcriber(engine, source, commits)
        for t in stride(from: 0.25, through: 2.25, by: 0.25) {
            source.grow(to: t)
            try await live.step(end: source.sampleCount, final: false)
        }
        let before = engine.windows.count
        source.grow(to: 2.4)
        let r = try await live.finish(audio: nil)
        #expect(engine.windows.count == before)
        #expect(r.finalText == "one two three")
        #expect(commits.all.last?.final == true)

        // Speech after the last pass: a final pass runs.
        let source2 = ToneSource()
        let engine2 = TimelineEngine("one two three four", source: source2)
        let live2 = transcriber(engine2, source2, Commits())
        for t in stride(from: 0.25, through: 1.5, by: 0.25) {
            source2.grow(to: t)
            try await live2.step(end: source2.sampleCount, final: false)
        }
        let before2 = engine2.windows.count
        source2.grow(to: 2.4)
        let r2 = try await live2.finish(audio: nil)
        #expect(engine2.windows.count == before2 + 1)
        #expect(r2.finalText == "one two three four")
    }

    @Test func loopRunsPassesWhileAudioGrows() async throws {
        let source = ToneSource()
        let engine = TimelineEngine("one two three four five six seven", source: source)
        let commits = Commits()
        let live = LiveTranscriber(engine: engine, corrector: nil, source: source,
                                   settings: .init(intervalMs: 50), onCommit: { commits.add($0) })
        await live.start()
        for t in stride(from: 0.1, through: 3.8, by: 0.1) {
            source.grow(to: t)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let r = try await live.finish(audio: nil)
        #expect(r.finalText == "one two three four five six seven")
        #expect(r.passes > 5)
        #expect(commits.all.contains { !$0.final })
    }
}

@Suite struct LiveTypingTests {
    @Test func keyChunksNeverSplitACharacter() {
        let ascii = String(repeating: "abcdefghij", count: 4) + "xyz"
        #expect(LiveText.keyChunks(ascii).map(\.utf16.count) == [20, 20, 3])
        let family = "👨‍👩‍👧‍👦"                                  // 11 UTF-16 units, one character
        let mixed = "hello " + family + " café 🇺🇸 naïve e\u{301}" + family + family
        let chunks = LiveText.keyChunks(mixed)
        #expect(chunks.joined() == mixed)
        #expect(chunks.allSatisfy { $0.utf16.count <= 20 })
        #expect(chunks.contains { $0.contains(family) })
        #expect(chunks.map(\.count).reduce(0, +) == mixed.count)
        #expect(LiveText.keyChunks("").isEmpty)
    }

    @Test func spacingAcrossPiecesAndAroundTheCursor() {
        var afterWord = LiveTypingText(before: .character("d"))
        #expect(afterWord.delta(text: "Hello", separator: "") == " Hello")
        #expect(afterWord.delta(text: ", world", separator: "") == ", world")
        #expect(afterWord.delta(text: "again.", separator: " ") == " again.")
        #expect(afterWord.closing() == " ")
        #expect(afterWord.typed == " Hello, world again. ")
        #expect(afterWord.backspaces == 21)

        var atStart = LiveTypingText(before: .start)
        #expect(atStart.delta(text: "Hi", separator: "") == "Hi")
        var afterParen = LiveTypingText(before: .character("("))
        #expect(afterParen.delta(text: "see", separator: "") == "see")
        var nothing = LiveTypingText(before: .unknown)
        #expect(nothing.closing() == "")
        #expect(nothing.backspaces == 0)

        var emoji = LiveTypingText(before: .unknown)
        _ = emoji.delta(text: "ok 👍🏽", separator: "")
        #expect(emoji.backspaces == 4)                      // characters, not UTF-16 units
    }

    @Test func separatorsAndSentenceContinuity() {
        #expect(LiveText.separator(after: "one", before: "two") == " ")
        #expect(LiveText.separator(after: "one", before: ", two") == "")
        #expect(LiveText.separator(after: "(", before: "two") == "")
        #expect(LiveText.separator(after: "", before: "two") == "")
        #expect(LiveText.continuing("and then", after: "It works.") == "And then")
        #expect(LiveText.continuing("and then", after: "It works") == "and then")
        #expect(LiveText.continuing("and then", after: "\"Done!\"") == "And then")
        #expect(LiveText.continuing("and then", after: "well...") == "and then")
        #expect(LiveText.continuing("/jiv now", after: "Done.") == "/jiv now")
        #expect(LiveText.continuing("\"so\" it", after: "Done.") == "\"So\" it")
    }

    @Test func eraseOnlyWhenFocusIsUnchanged() {
        #expect(LiveTyping.backspacesOnCancel(typed: 12, sameApp: true, sameElement: true) == 12)
        #expect(LiveTyping.backspacesOnCancel(typed: 12, sameApp: false, sameElement: true) == 0)
        #expect(LiveTyping.backspacesOnCancel(typed: 12, sameApp: true, sameElement: false) == 0)
        #expect(LiveTyping.backspacesOnCancel(typed: 12, sameApp: true, sameElement: nil) == 0)
        #expect(LiveTyping.backspacesOnCancel(typed: 0, sameApp: true, sameElement: true) == 0)
    }

    @Test func agreementIgnoresCaseAndPunctuation() {
        #expect(LiveText.agreed(["Hello,", "world"], ["hello", "World.", "again"]) == 2)
        #expect(LiveText.agreed(["a", "b"], ["a", "c"]) == 1)
        #expect(LiveText.agreed([], ["a"]) == 0)
        #expect(LiveText.isPrefix("run", of: "run /use-subs"))
        #expect(!LiveText.isPrefix("run slash use", of: "run /use-subs"))
    }

    @Test func newWordsStartAfterTheRepeatedCommittedTail() {
        func w(_ text: String, _ start: Double, _ end: Double) -> TimedWord { TimedWord(text: text, start: start, end: end) }
        // Timings drifted a quarter second: "put this" is still recognised as committed.
        let drifted = [w("to", 16.6, 16.8), w("just", 16.8, 16.95), w("put", 16.95, 17.11), w("this", 17.11, 17.27), w("machine", 17.27, 17.6)]
        #expect(LiveText.firstNew(drifted, committed: ["to", "just", "put", "this"], cut: 17.03) == 4)
        // "the" repeats later: the match nearest the cut wins, and never across a word ("fo|r the").
        let repeated = [w("The", 4.16, 4.40), w("one", 4.40, 4.56), w("we", 4.56, 4.72), w("made", 4.72, 4.96), w("for", 4.96, 5.12), w("the", 5.12, 5.28)]
        #expect(LiveText.firstNew(repeated, committed: ["like", "sidebar?", "The"], cut: 4.44) == 1)
        // A split word heard joined: "Ultra" "fast" committed, "Ultrafast" heard.
        let joined = [w("Jev", 1.56, 1.88), w("Ultrafast", 1.88, 2.28), w("or", 2.36, 2.44)]
        #expect(LiveText.firstNew(joined, committed: ["Jev", "Ultra", "fast"], cut: 2.2) == 2)
        // No context heard: a new word just before a late cut is kept, the committed word is not.
        let bare = [w("Can", 14.72, 14.80), w("we", 14.88, 15.04)]
        #expect(LiveText.firstNew(bare, committed: ["deployment", "vehicles."], cut: 14.86) == 0)
        let again = [w("vehicle", 14.5, 14.9), w("Can", 14.95, 15.1)]
        #expect(LiveText.firstNew(again, committed: ["deployment", "vehicles."], cut: 14.86) == 1)
        let respelled = [w("Jev", 0.48, 0.80), w("Ultra", 0.88, 1.12)]
        #expect(LiveText.firstNew(respelled, committed: ["any", "Jeff"], cut: 0.72) == 1)
    }

    @Test func lastPauseByEnergy() {
        var s = [Float](repeating: 0.3, count: 16_000 * 3)
        for i in 16_000..<24_000 { s[i] = 0.0005 }           // a pause from 1.0 to 1.5 s
        let at = Silence.lastPause(in: s[...])!
        #expect(at > 16_000 && at < 24_000)
        #expect(Silence.lastPause(in: [Float](repeating: 0.3, count: 32_000)[...]) == nil)
        #expect(Silence.endsQuiet(s[0..<24_000], seconds: 0.4))
        #expect(!Silence.endsQuiet(s[...], seconds: 0.4))
    }
}

@Suite struct ParakeetWordsTests {
    private func t(_ token: String, _ conf: Float, _ at: Double) -> TokenTiming {
        TokenTiming(token: token, tokenId: 0, startTime: at, endTime: at + 0.08, confidence: conf)
    }

    @Test func groupsPiecesIntoWordsAndDropsTheDecodersBabble() {
        let tokens = [
            t("▁Make", 0.98, 0.0), t("▁a", 0.99, 0.2), t("▁fen", 0.9, 0.3), t("ce", 0.97, 0.4), t(".", 0.9, 0.5),
            t("▁Or", 0.01, 0.9), t("▁ex", 0.01, 1.0), t("act", 0.2, 1.1), t("ly", 1.0, 1.2),   // babble in a pause
            t("▁Ex", 0.03, 1.5), t("o", 0.04, 1.6), t("▁watt", 0.02, 1.7),                    // a split term
        ]
        let words = ParakeetEngine.words(from: tokens, keepingTerms: ["exowatt"])
        #expect(words.map(\.text) == ["Make", "a", "fence.", "Exo", "watt"])
        #expect(words[2].start == 0.3 && abs(words[2].end - 0.58) < 1e-9)
        #expect(ParakeetEngine.words(from: tokens).map(\.text) == ["Make", "a", "fence."])
    }
}
