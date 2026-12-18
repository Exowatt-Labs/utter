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
/// and keep up to three seconds before the cut as context, starting at a pause, whose words are
/// dropped: every pass stays a few seconds long however long the dictation runs. Words the
/// engine puts where the audio is quiet are dropped too (models invent words in silence), and
/// words within half a second of the end of the audio wait for the next pass. Engines without timings transcribe from the last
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
        /// Committed audio kept before the cut, at most (timed engines), so the engine hears the
        /// sentence in progress. The window starts at the last pause in it (a model started
        /// mid-word invents words), else 1.5 s before the cut.
        public var context = 3.0
        /// The shortest quiet stretch a window may start in.
        public var startPause = 0.25
        /// Words ending this close to the end of the audio are still being heard: not committed.
        public var edge = 0.5
        /// A quiet tail this long is a pause: the last words are committed too.
        public var pause = 0.5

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
    /// The dictionary terms squashed ("devbox"), for `settle`.
    private let terms: [String]
    private let corrector: Corrector?
    private var source: any LiveAudioSource
    private let onCommit: @Sendable (Commit) -> Void
    private let onPreview: (@Sendable (String) -> Void)?
    private let now: @Sendable () -> Double

    private static let rate = AudioBuffer16k.sampleRate
    /// A pass whose audio ends this quiet heard the last word whole.
    static let releaseQuiet = 0.25

    /// At key-up: the uncommitted words of the last pass, when it ended in a pause and the audio
    /// since is quiet too; nil when a final pass is needed.
    private func settledAtRelease() -> [String]? {
        guard let pass = settledPass else { return nil }
        let end = source.sampleCount
        guard end >= pass.end else { return nil }
        let rest = Silence.frames(source.samples(pass.end..<end)[...])
        return rest.allSatisfy({ $0 < pass.quiet }) ? previous : nil
    }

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
    /// Passes in a row that heard nothing usable right after the cut (see `windowStart`).
    private var stuck = 0
    /// Key-up was handled; a pass still running must not touch anything.
    private var finished = false
    /// The last pass, when it ended in a pause and missed nothing: where its audio ended and its
    /// quiet level. At key-up with only quiet since, its words are final.
    private var settledPass: (end: Int, quiet: Float)?
    /// One line per pass, for tests and tuning.
    var trace: (@Sendable (String) -> Void)?
    func setTrace(_ t: (@Sendable (String) -> Void)?) { trace = t }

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
        self.terms = hints.terms.map(LiveText.key)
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
        if let audio { source = FixedAudio(audio) }
        if let heard = settledAtRelease() {
            // The last pass heard the speech end and nothing was said since: its words are the
            // rest, with no pass to wait for. A pass still running is ignored.
            finished = true
            commit(heard, final: true)
        } else {
            if let current { await current.value }
            try await step(end: source.sampleCount, final: true)
            finished = true
        }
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
        guard end > cut else { return quiet(final) }
        let earliest = max(0, cut - Int(settings.context * rate))
        let span = source.samples(earliest..<end)
        guard span.count == end - earliest else { return }   // the recording ended under this pass
        let start = windowStart(span, from: earliest)
        let audio = Array(span[(start - earliest)...])
        let cutSec = Double(cut) / rate, endSec = Double(end) / rate
        if DictationPipeline.peak(audio[(cut - start)...]) < DictationPipeline.silencePeak {
            // Silence since the cut: no pass, and keep only the last two seconds in play.
            previous = []
            settledPass = nil
            if !final, endSec - cutSec > 2 { cut = max(cut, end - Int(2 * rate)) }
            return quiet(final)
        }
        let t0 = now()
        let r = try await engine.transcribeTimed(AudioBuffer16k(samples: audio), prompt: hints)
        engineSeconds += now() - t0
        passes += 1
        if cancelled || finished { return }

        let base = Double(start) / rate
        let levels = Silence.frames(audio[...])
        let loud = Silence.threshold(levels)
        let heard = r.words.map { TimedWord(text: $0.text, start: $0.start + base, end: $0.end + base) }
        let words = heard[LiveText.firstNew(heard, committed: committedRaw, cut: cutSec)...]
            .filter { Silence.heard($0.start - base, $0.end - base, levels: levels, threshold: loud) }
        var texts = words.map(\.text)
        if texts.isEmpty, !previous.isEmpty {
            // Models sometimes decode a window with speech to nothing: no news, not silence. At
            // key-up the last pass's words stand in for it.
            guard final else {
                settledPass = nil
                stuck += 1
                return preview()
            }
            texts = previous
        }

        var k = texts.count
        if !final {
            let paused = Silence.quietTail(levels, seconds: settings.pause, threshold: loud)
            settledPass = Silence.quietTail(levels, seconds: Self.releaseQuiet, threshold: loud) ? (end, loud) : nil
            let settled = paused ? texts.count : min(texts.count - 1, words.prefix { $0.end <= endSec - settings.edge }.count)
            // Speech the pass put no word in (after the cut or between words): it missed words.
            // Nothing past the hole is committed; a later pass, starting nearer, hears them.
            let relative = words.map { TimedWord(text: $0.text, start: $0.start - base, end: $0.end - base) }
            let whole = Silence.beforeHole(relative, from: cutSec - base, levels: levels, threshold: loud)
            if whole < words.count { settledPass = nil }
            stuck = whole == 0 && !words.isEmpty ? stuck + 1 : 0
            k = settle(texts, min(LiveText.agreed(previous, texts), settled, whole))
            let uncommitted = endSec - cutSec
            if uncommitted > settings.maxWindow + 2 {
                k = texts.count
            } else if uncommitted > settings.maxWindow {
                k = max(k, min(texts.count - 1, whole))
            }
        }
        trace?(String(format: "pass %.2f-%.2f cut %.2f: ", base, endSec, cutSec)
               + r.words.map { String(format: "%@[%.2f-%.2f]", $0.text, $0.start + base, $0.end + base) }.joined(separator: " ")
               + " | new \(texts.joined(separator: " ")) | prev \(previous.joined(separator: " ")) | commit \(texts[..<k].joined(separator: " "))")
        if k > 0 {
            commit(Array(texts[..<k]), final: final)
            if k <= words.count { cut = max(cut, min(end, Int((words[k - 1].end * rate).rounded()))) }
        } else if texts.isEmpty, !final, endSec - cutSec > 2,
                  Silence.loudSeconds(levels, from: cutSec - base, to: endSec - 2 - base, threshold: loud) == 0 {
            // Nothing said for a while: keep only the last two seconds in play. A pass that heard
            // nothing in audio with speech moves nothing.
            cut = max(cut, end - Int(2 * rate))
        }
        previous = Array(texts[k...])
        preview()
    }

    /// Where a timed pass starts: in the last pause of the committed audio before the cut, else
    /// 1.5 s before the cut. `span` starts at sample `from`.
    private func windowStart(_ span: [Float], from: Int) -> Int {
        guard cut > 0 else { return 0 }
        // Passes that keep missing the speech after the cut get a different start: an engine
        // can drop the first words of a window the same way every time.
        switch stuck % 3 {
        case 1: return max(from, cut - Int(1.5 * Double(Self.rate)))
        case 2: return max(from, cut - Self.rate / 2)
        default: break
        }
        let latest = cut - Self.rate / 4
        if latest > from, let pause = Silence.lastPause(in: span[0..<(latest - from)], minimum: settings.startPause) {
            return from + pause
        }
        return max(from, cut - Int(1.5 * Double(Self.rate)))
    }

    private func plainPass(end: Int, final: Bool) async throws {
        let rate = Self.rate
        if !final, end - cut > Int(settings.maxWindow * Double(rate)) {
            // A long stretch: cut at its last pause (after the first two seconds) and commit
            // everything before it, so the next window starts short.
            let from = cut + 2 * rate
            let at = Silence.lastPause(in: source.samples(from..<end)[...]).map { from + $0 } ?? end
            let words = try await plainWords(cut..<at)
            if cancelled || finished { return }
            commit(Array(words.dropFirst(inWindow)), final: false)
            cut = at
            inWindow = 0
            previous = []
            settledPass = nil
            return
        }
        guard end > cut else { return quiet(final) }
        let audio = source.samples(cut..<end)
        guard audio.count == end - cut else { return }
        if DictationPipeline.peak(audio[...]) < DictationPipeline.silencePeak {
            previous = []
            settledPass = nil
            if !final, inWindow == 0, end - cut > 2 * rate { cut = end - rate }
            return quiet(final)
        }
        let all = try await plainWords(cut..<end, audio: audio)
        if cancelled || finished { return }
        let texts = Array(all.dropFirst(inWindow))
        var k = texts.count
        if !final {
            let paused = Silence.endsQuiet(audio[...], seconds: settings.pause)
            let levels = Silence.frames(audio[...])
            settledPass = Silence.quietTail(levels, seconds: Self.releaseQuiet, threshold: Silence.threshold(levels))
                ? (end, Silence.threshold(levels)) : nil
            k = settle(texts, min(LiveText.agreed(previous, texts), paused ? texts.count : max(0, texts.count - 1)))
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

    /// Shrinks a commit of `k` words until it does not end on the start of a slash command or of
    /// a dictionary term ("dev" of "devbox": the next pass may hear the whole term), and
    /// correcting it alone matches correcting all of `words`.
    private func settle(_ words: [String], _ k: Int) -> Int {
        var k = max(0, k)
        while k > 0, k < words.count, LiveText.startsTerm(words[k - 1], terms) { k -= 1 }
        guard let corrector else { return k }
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
