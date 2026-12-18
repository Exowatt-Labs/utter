import Foundation

/// Why a dictation produced no transcript.
public enum DictationError: Error, LocalizedError, Equatable, Sendable {
    /// Too short or silent; the engine was not asked (Whisper invents text for silence).
    case noSpeech

    public var errorDescription: String? {
        switch self {
        case .noSpeech: return "no speech heard"
        }
    }
}

/// Where a transcript was kept.
public enum PersistOutcome: String, Codable, Sendable {
    /// In Postgres.
    case stored
    /// In the spool, waiting for Postgres.
    case spooled
    /// History is off.
    case disabled
    /// Neither Postgres nor the spool took it.
    case failed
}

/// Keeps every transcript: Postgres first, the JSONL spool when Postgres is
/// down or the insert fails. Never throws, so a storage problem can't stop
/// the text reaching the cursor.
public protocol TranscriptRecorder: Sendable {
    func record(_ transcript: Transcript) async -> PersistOutcome
}

/// audio -> engine (with dictionary hints) -> corrector -> optional LLM
/// cleanup -> Transcript, kept (Postgres or spool) before it is returned, so
/// the caller inserts only what is already saved.
public actor DictationPipeline {
    /// The app the text is going to, recorded with the transcript.
    public struct Target: Sendable, Equatable {
        public var bundleId: String?
        public var name: String?

        public init(bundleId: String?, name: String?) {
            self.bundleId = bundleId
            self.name = name
        }
    }

    /// A transcript plus where it was kept and how long each step took.
    public struct Outcome: Sendable {
        public var transcript: Transcript
        public var persisted: PersistOutcome
        public var engineMs: Int
        public var correctMs: Int
        public var cleanupMs: Int
        public var persistMs: Int
    }

    public typealias EngineProvider = @Sendable (_ id: String) async throws -> any STTEngine
    public typealias TermLoader = @Sendable () async -> [DictionaryTerm]

    /// Shorter recordings are taps, not speech.
    public static let minimumMs = 250
    /// Peak amplitude below this is silence (about -46 dBFS).
    public static let silencePeak: Float = 0.005

    private var config: Config
    private let engineFor: EngineProvider
    private let loadTerms: TermLoader
    private let recorder: TranscriptRecorder
    private let clock: @Sendable () -> Date

    private var terms: [DictionaryTerm]?
    private var corrector = Corrector(terms: [], phonetic: true)

    public init(config: Config, engines: EngineRegistry, transcripts: TranscriptStore?, dictionary: DictionaryStore?, spool: Spool) {
        self.init(
            config: config,
            engine: { id in try await engines.engine(id) },
            terms: { await Self.loadTerms(mirror: Paths.dictionaryMirror, store: dictionary) },
            recorder: HistoryService(enabled: config.history.enabled, transcripts: transcripts, spool: spool)
        )
    }

    public init(
        config: Config,
        engine: @escaping EngineProvider,
        terms: @escaping TermLoader,
        recorder: TranscriptRecorder,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.config = config
        self.engineFor = engine
        self.loadTerms = terms
        self.recorder = recorder
        self.clock = clock
    }

    public func update(config: Config) {
        let phoneticChanged = config.dictionary.phonetic != self.config.dictionary.phonetic
        self.config = config
        if phoneticChanged, let terms {
            corrector = Corrector(terms: terms, phonetic: config.dictionary.phonetic)
        }
    }

    /// Re-reads the dictionary (after `utter dict fix`, a mirror change or `reload`).
    public func reloadDictionary() async {
        let loaded = await loadTerms()
        terms = loaded
        corrector = Corrector(terms: loaded, phonetic: config.dictionary.phonetic)
        // Loads the word list now (on this actor, off the main thread), not
        // during the first dictation.
        _ = corrector.correct("warm up")
    }

    public var termCount: Int { terms?.count ?? 0 }

    /// Loads and warms the active engine so the first dictation is fast.
    public func prepare() async throws {
        if terms == nil { await reloadDictionary() }
        try await engineFor(config.engine.active).prepare()
    }

    public func run(_ audio: AudioBuffer16k, target: Target?) async throws -> Transcript {
        try await process(audio, target: target).transcript
    }

    public func process(_ audio: AudioBuffer16k, target: Target?) async throws -> Outcome {
        let started = clock()
        guard audio.durationMs >= Self.minimumMs, Self.peak(audio.samples) >= Self.silencePeak else {
            throw DictationError.noSpeech
        }
        if terms == nil { await reloadDictionary() }
        let config = self.config
        let useDictionary = config.dictionary.enabled

        let engine = try await engineFor(config.engine.active)
        try await engine.prepare()
        let hints = useDictionary && Self.wantsHints(engine.id, config) ? PromptBuilder.hints(
            for: terms ?? [], maxTerms: config.engine.whisper.promptMaxTerms
        ) : .none
        // The registry's handles say which engine did the work (parakeet stands in for phonon
        // while phonon compiles on first launch); the transcript records that one.
        var used = (engine: engine.id, model: Self.modelName(engine.id, config))
        let heard: String
        if let routed = engine as? RoutedSTTEngine {
            let r = try await routed.transcribeRouted(audio, prompt: hints)
            heard = r.text
            used = (r.engine, r.model)
        } else {
            heard = try await engine.transcribe(audio, prompt: hints)
        }
        let raw = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        let transcribed = clock()
        guard !raw.isEmpty else { throw DictationError.noSpeech }

        var text = raw
        var corrections: [Correction] = []
        if useDictionary {
            (text, corrections) = corrector.correct(raw)
        }
        let corrected = clock()

        if config.cleanup.enabled {
            // Returns the corrected text unchanged on any failure.
            let cleaned = await LLMCleanup(config: config.cleanup).clean(text).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { text = cleaned }
        }
        let cleaned = clock()

        let transcript = Transcript(
            createdAt: started,
            rawText: raw,
            finalText: text,
            corrections: corrections,
            engine: used.engine,
            model: used.model,
            audioMs: audio.durationMs,
            latencyMs: Self.ms(started, cleaned),
            appBundleId: target?.bundleId,
            appName: target?.name
        )
        let persisted = await recorder.record(transcript)
        let done = clock()
        return Outcome(
            transcript: transcript,
            persisted: persisted,
            engineMs: Self.ms(started, transcribed),
            correctMs: Self.ms(transcribed, corrected),
            cleanupMs: Self.ms(corrected, cleaned),
            persistMs: Self.ms(cleaned, done)
        )
    }

    // MARK: - Live dictation

    /// A live dictation over audio still being captured, with the active engine, the dictionary
    /// hints and the corrector as they are now. Call `start()` on it.
    public func live(
        source: any LiveAudioSource,
        onCommit: @escaping @Sendable (LiveTranscriber.Commit) -> Void,
        onPreview: (@Sendable (String) -> Void)? = nil
    ) async throws -> LiveTranscriber {
        if terms == nil { await reloadDictionary() }
        let config = self.config
        let engine = try await engineFor(config.engine.active)
        let useDictionary = config.dictionary.enabled
        let hints = useDictionary && Self.wantsHints(engine.id, config)
            ? PromptBuilder.hints(for: terms ?? [], maxTerms: config.engine.whisper.promptMaxTerms) : .none
        return LiveTranscriber(engine: engine, hints: hints, corrector: useDictionary ? corrector : nil, source: source,
                               settings: .init(intervalMs: config.live.intervalMs), onCommit: onCommit, onPreview: onPreview)
    }

    /// LLM cleanup of a live result when it is on (the text then goes in at key-up, not typed).
    public func cleanup(_ text: String) async -> String {
        guard config.cleanup.enabled else { return text }
        let cleaned = await LLMCleanup(config: config.cleanup).clean(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? text : cleaned
    }

    /// Keeps a finished live dictation (after its text went in, off the typing path).
    public func keep(_ r: LiveTranscriber.Result, finalText: String, engine: String, startedAt: Date, latencyMs: Int,
                     target: Target?) async -> (Transcript, PersistOutcome) {
        let t = Transcript(createdAt: startedAt, rawText: r.rawText, finalText: finalText, corrections: r.corrections,
                           engine: engine, model: Self.modelName(engine, config), audioMs: r.audioMs, latencyMs: latencyMs,
                           appBundleId: target?.bundleId, appName: target?.name)
        return (t, await recorder.record(t))
    }

    // MARK: - Helpers

    /// Each engine has its own switch for decode-time hints.
    static func wantsHints(_ engine: String, _ config: Config) -> Bool {
        switch engine {
        // Phonon has no decode-time vocabulary; the terms are for parakeet when it stands in.
        case "phonon": return config.engine.parakeet.useVocabulary
        case "whisper": return config.engine.whisper.usePrompt
        case "parakeet": return config.engine.parakeet.useVocabulary
        case "openai": return config.engine.openai.sendPrompt
        default: return true
        }
    }

    public static func modelName(_ engine: String, _ config: Config) -> String {
        switch engine {
        case "phonon": return PhononEngine.modelName
        case "whisper": return config.engine.whisper.model
        case "parakeet": return ParakeetEngine.modelName
        case "openai": return config.engine.openai.model
        default: return ""
        }
    }

    public static func peak<C: Collection>(_ samples: C) -> Float where C.Element == Float {
        samples.reduce(0) { max($0, abs($1)) }
    }

    private static func ms(_ a: Date, _ b: Date) -> Int {
        max(0, Int((b.timeIntervalSince(a) * 1000).rounded()))
    }

    /// The dictionary as the app sees it: the JSON mirror (works with
    /// Postgres down), else Postgres, else nothing.
    public static func loadTerms(mirror: URL, store: DictionaryStore?) async -> [DictionaryTerm] {
        if FileManager.default.fileExists(atPath: mirror.path), let terms = try? DictionaryMirror(url: mirror).read() {
            return terms
        }
        if let store, let terms = try? await store.list() { return terms }
        return []
    }
}
