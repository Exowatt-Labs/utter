import Foundation

/// Audio that is still being captured, read while it grows.
public protocol LiveAudioSource: Sendable {
    /// Samples captured so far (16 kHz mono).
    var sampleCount: Int { get }
    /// The samples in `range`, clamped to what has been captured.
    func samples(_ range: Range<Int>) -> [Float]
}

/// A finished recording (the audio at key-up) or a test clip.
public struct FixedAudio: LiveAudioSource {
    public let all: [Float]
    public init(_ samples: [Float]) { all = samples }
    public var sampleCount: Int { all.count }
    public func samples(_ range: Range<Int>) -> [Float] {
        let r = range.clamped(to: 0..<all.count)
        return Array(all[r])
    }
}

/// Live dictation: transcribes while you talk and commits words once two passes in a row agree on
/// them (LocalAgreement-2). Committed text is final: it is typed at once and never taken back.
///
/// While recording, every `interval` with at least 150 ms of new audio, one pass transcribes the
/// uncommitted audio with the active engine (one pass at a time, so a slow engine just runs them
/// back to back). The last word of a pass is held back unless the speaker paused, because a word
/// still being spoken changes. The dictionary corrector runs on the joined uncommitted words, and
/// a piece is committed only where correcting it alone gives the same words as correcting it with
/// what follows, so a slash command or a multi-word alias heard across passes is still fixed.
///
/// Engines with word timings (`TimedSTTEngine`) cut the audio at the end of the last committed word
/// and keep one second before the cut as context, whose words are dropped: every pass stays a few
/// seconds long however long the dictation runs. Engines without timings transcribe from the last
/// cut; past `maxWindow` they cut at the last pause (by energy) and commit everything before it.
///
/// On key-up, `finish` runs one last pass over the uncommitted tail and commits all of it.
public actor LiveTranscriber {
    public struct Settings: Sendable, Equatable {
        /// Seconds between passes.
        public var interval: Double
        /// A pass needs at least this much new audio.
        public var minimumNew = 0.15
        /// Uncommitted audio is committed by force past this (timed engines), and cut at a pause
        /// past it (the others), so a pass never covers more than about 12 s.
        public var maxWindow = 10.0
        /// Committed audio kept before the cut (timed engines), so the engine hears the word
        /// boundary and the sentence in progress.
        public var context = 1.0
        /// No word for this long at the end of a pass means a pause: the last word is committed too.
        public var pause = 0.8

        public init(intervalMs: Int = 250) {
            interval = Double(intervalMs) / 1000
        }
    }

    /// One committed piece: corrected text, and what goes between it and the text before.
    public struct Commit: Sendable, Equatable {
        public var text: String
        public var separator: String
        /// From the pass after key-up.
        public var final: Bool
    }

    public struct Result: Sendable, Equatable {
        /// The engine's words, joined.
        public var rawText: String
        /// The committed (corrected) text.
        public var finalText: String
        public var corrections: [Correction]
        public var audioMs: Int
        public var passes: Int
        /// Engine time over all passes.
        public var engineMs: Int
        /// The pass after key-up: waiting for a running pass, transcribing the tail, correcting.
        public var finalPassMs: Int
    }

    public let settings: Settings
    public nonisolated let engineID: String
    private let engine: any STTEngine
    private let timed: (any TimedSTTEngine)?
    private let hints: PromptHints
    private let corrector: Corrector?
    private var source: any LiveAudioSource
    private let onCommit: @Sendable (Commit) -> Void
    private let onPreview: (@Sendable (String) -> Void)?
    private let now: @Sendable () -> Double

    private static let rate = AudioBuffer16k.sampleRate

    /// Audio before this sample is committed.
    private var cut = 0
    /// Words of the latest pass that are not committed, for the next agreement.
    private var previous: [String] = []
    /// Engines without timings: words of the current window already committed.
    private var inWindow = 0
    private var committedRaw: [String] = []
    private var committedText = ""
    private var corrections: [Correction] = []
    private var passes = 0
    private var engineSeconds = 0.0
    private var lastEnd = 0
    private var loop: Task<Void, Never>?
    private var current: Task<Void, Never>?
    private var stopping = false
    private var cancelled = false

    public init(
        engine: any STTEngine,
        hints: PromptHints = .none,
        corrector: Corrector?,
        source: any LiveAudioSource,
        settings: Settings = Settings(),
        now: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
        onCommit: @escaping @Sendable (Commit) -> Void,
        onPreview: (@Sendable (String) -> Void)? = nil
    ) {
        self.engine = engine
        self.engineID = engine.id
        self.timed = engine as? any TimedSTTEngine
        self.hints = hints
        self.corrector = corrector
        self.source = source
        self.settings = settings
        self.now = now
        self.onCommit = onCommit
        self.onPreview = onPreview
    }

    /// Starts the passes. Call once capture is running.
    public func start() {
        guard loop == nil, !stopping else { return }
        loop = Task { await self.run() }
    }

    /// Stops after the running pass; nothing more is committed or previewed.
    public func cancel() {
        stopping = true
        cancelled = true
    }

    /// Key-up: waits for a running pass, transcribes the rest of `audio` (the whole recording) and
    /// commits it all. Throws `DictationError.noSpeech` when nothing was ever heard.
    public func finish(audio: [Float]?) async throws -> Result {
        let started = now()
        stopping = true
        if let current { await current.value }
        if let audio { source = FixedAudio(audio) }
        try await step(end: source.sampleCount, final: true)
        let finalMs = Int(((now() - started) * 1000).rounded())
        guard !committedText.isEmpty else { throw DictationError.noSpeech }
        return Result(rawText: committedRaw.joined(separator: " "), finalText: committedText, corrections: corrections,
                      audioMs: source.sampleCount * 1000 / Self.rate, passes: passes,
                      engineMs: Int((engineSeconds * 1000).rounded()), finalPassMs: finalMs)
    }

    /// Committed text so far.
    public var text: String { committedText }

    // MARK: - The loop

    private func run() async {
        var lastStart = -Double.infinity
        while !stopping {
            let wait = lastStart + settings.interval - now()
            if wait > 0 {
                try? await Task.sleep(nanoseconds: UInt64(wait * 1e9))
                continue
            }
            let end = source.sampleCount
            if end - lastEnd < Int(settings.minimumNew * Double(Self.rate)) {
                try? await Task.sleep(nanoseconds: 20_000_000)
                continue
            }
            guard !stopping else { break }
            lastStart = now()
            let pass = Task { _ = try? await self.step(end: end, final: false) }
            current = pass
            await pass.value
            current = nil
            lastEnd = end
        }
    }

    // MARK: - One pass

    /// Transcribes the uncommitted audio up to `end` and commits what is settled (everything when
    /// `final`). Internal for tests, which drive passes without a clock.
    func step(end: Int, final: Bool) async throws {
        if cancelled { return }
        if let timed {
            try await timedPass(timed, end: end, final: final)
        } else {
            try await plainPass(end: end, final: final)
        }
    }

    private func timedPass(_ engine: any TimedSTTEngine, end: Int, final: Bool) async throws {
        let rate = Double(Self.rate)
        let start = max(0, cut - Int(settings.context * rate))
        let cutSec = Double(cut) / rate, endSec = Double(end) / rate
        guard end > cut else { return quiet(final) }
        let audio = source.samples(start..<end)
        if DictationPipeline.peak(audio[(cut - start)...]) < DictationPipeline.silencePeak {
            // Silence since the cut: no pass, and keep only the last two seconds in play.
            previous = []
            if !final, endSec - cutSec > 2 { cut = max(cut, end - Int(2 * rate)) }
            return quiet(final)
        }
        let t0 = now()
        let r = try await engine.transcribeTimed(AudioBuffer16k(samples: audio), prompt: hints)
        engineSeconds += now() - t0
        passes += 1
        if cancelled { return }

        let base = Double(start) / rate
        var words = r.words
            .map { TimedWord(text: $0.text, start: $0.start + base, end: $0.end + base) }
            .filter { ($0.start + $0.end) / 2 >= cutSec }   // the context's words were committed before
        if let first = words.first, let last = committedRaw.last,
           LiveText.key(first.text) == LiveText.key(last), first.start < cutSec + 0.15 {
            words.removeFirst()                              // the committed word again, straddling the cut
        }
        let texts = words.map(\.text)

        var k = texts.count
        if !final {
            let paused = words.last.map { endSec - $0.end >= settings.pause } ?? false
            k = settle(texts, min(LiveText.agreed(previous, texts), paused ? texts.count : texts.count - 1))
            let uncommitted = endSec - cutSec
            if uncommitted > settings.maxWindow + 2 { k = texts.count } else if uncommitted > settings.maxWindow { k = max(k, texts.count - 1) }
        }
        if k > 0 {
            commit(Array(texts[..<k]), final: final)
            cut = max(cut, min(end, Int((words[k - 1].end * rate).rounded())))
        } else if texts.isEmpty, !final, endSec - cutSec > 2 {
            cut = max(cut, end - Int(2 * rate))
        }
        previous = Array(texts[k...])
        preview()
    }

    private func plainPass(end: Int, final: Bool) async throws {
        let rate = Self.rate
        if !final, end - cut > Int(settings.maxWindow * Double(rate)) {
            // A long stretch: cut at its last pause (after the first two seconds) and commit
            // everything before it, so the next window starts short.
            let from = cut + 2 * rate
            let at = Silence.lastPause(in: source.samples(from..<end)[...]).map { from + $0 } ?? end
            let words = try await plainWords(cut..<at)
            if cancelled { return }
            commit(Array(words.dropFirst(inWindow)), final: false)
            cut = at
            inWindow = 0
            previous = []
            return
        }
        guard end > cut else { return quiet(final) }
        let audio = source.samples(cut..<end)
        if DictationPipeline.peak(audio[...]) < DictationPipeline.silencePeak {
            previous = []
            if !final, inWindow == 0, end - cut > 2 * rate { cut = end - rate }
            return quiet(final)
        }
        let all = try await plainWords(cut..<end, audio: audio)
        if cancelled { return }
        let texts = Array(all.dropFirst(inWindow))
        var k = texts.count
        if !final {
            let paused = Silence.endsQuiet(audio[...], seconds: settings.pause)
            k = settle(texts, min(LiveText.agreed(previous, texts), paused ? texts.count : texts.count - 1))
        }
        commit(Array(texts[..<k]), final: final)
        inWindow += k
        previous = Array(texts[k...])
        preview()
    }

    private func plainWords(_ range: Range<Int>, audio: [Float]? = nil) async throws -> [String] {
        let samples = audio ?? source.samples(range)
        let t0 = now()
        let text = try await engine.transcribe(AudioBuffer16k(samples: samples), prompt: hints)
        engineSeconds += now() - t0
        passes += 1
        return LiveText.words(text)
    }

    /// Shrinks a commit of `k` words until it does not end on the start of a slash command and
    /// correcting it alone matches correcting all of `words`.
    private func settle(_ words: [String], _ k: Int) -> Int {
        guard let corrector else { return max(0, k) }
        var k = max(0, k)
        let whole = corrector.correct(words.joined(separator: " ")).text
        while k > 0 {
            if LiveText.startsCommand(words[k - 1]) { k -= 1; continue }
            if !LiveText.isPrefix(corrector.correct(words[..<k].joined(separator: " ")).text, of: whole) { k -= 1; continue }
            break
        }
        return k
    }

    private func commit(_ words: [String], final: Bool) {
        guard !words.isEmpty, !cancelled else { return }
        let raw = words.joined(separator: " ")
        var text = raw
        if let corrector {
            let r = corrector.correct(raw)
            text = r.text
            corrections += r.corrections
        }
        text = LiveText.continuing(text.trimmingCharacters(in: .whitespacesAndNewlines), after: committedText)
        committedRaw += words
        guard !text.isEmpty else { return }
        let separator = LiveText.separator(after: committedText, before: text)
        committedText += separator + text
        onCommit(Commit(text: text, separator: separator, final: final))
    }

    /// A pass that heard nothing new still refreshes the preview.
    private func quiet(_ final: Bool) {
        if !final { preview() }
    }

    private func preview() {
        guard let onPreview, !cancelled else { return }
        var pending = previous.joined(separator: " ")
        if let corrector, !pending.isEmpty { pending = corrector.correct(pending).text }
        pending = LiveText.continuing(pending, after: committedText)
        let sep = pending.isEmpty ? "" : LiveText.separator(after: committedText, before: pending)
        onPreview(committedText + sep + pending)
    }
}
