import FluidAudio
import Foundation

/// NVIDIA Parakeet TDT 0.6B v3 on the Neural Engine through FluidAudio's `AsrManager`, set up like
/// our on-device benchmark: library defaults (int8 encoder, preprocessor on CPU, the rest on
/// CPU + ANE) and a fresh decoder state per utterance.
///
/// Dictionary terms go in as FluidAudio's decode-time custom vocabulary (a hotword bonus on the TDT
/// joint's top-K logits) when `engine.parakeet.useVocabulary` is on. In the benchmark that fixed
/// many proper nouns, but sometimes emitted a term in lower case or hyphenated ("acme-corp" for a
/// camel-case "AcmeCorp"). We keep FluidAudio's output as is: the corrector that runs next restores
/// the canonical spelling of known terms.
public actor ParakeetEngine: TimedSTTEngine {
    public nonisolated let id = "parakeet"
    public nonisolated let config: Config.Engine.Parakeet
    /// `<models>/parakeet-tdt-0.6b-v3`. FluidAudio resolves `<parent>/<repo folder>` itself, so the
    /// folder must have exactly this name.
    public nonisolated let modelDirectory: URL
    public static let modelName = "parakeet-tdt-0.6b-v3"

    private let progress: EngineProgressHandler?
    private var manager: AsrManager?
    private var loading: Task<AsrManager, Error>?
    private var vocabulary: [String] = []

    public init(config: Config.Engine.Parakeet, modelsDir: URL = Paths.modelsDir,
                progress: EngineProgressHandler? = nil) {
        self.config = config
        self.modelDirectory = Self.modelDirectory(in: modelsDir)
        self.progress = progress
    }

    public static func modelDirectory(in modelsDir: URL) -> URL {
        modelsDir.appendingPathComponent(Repo.parakeetV3.folderName, isDirectory: true)
    }

    /// Every Core ML bundle and the vocabulary file are on disk (no network, no load).
    public static func isInstalled(in modelsDir: URL = Paths.modelsDir) -> Bool {
        AsrModels.modelsExist(at: modelDirectory(in: modelsDir), version: .v3)
    }

    public var isLoaded: Bool { manager != nil }

    /// Downloads the model if it is missing, then loads it. The first load on a Mac compiles the
    /// models for the Neural Engine (14-35 s on an M-series laptop); Core ML caches the result per
    /// process, so later launches load in well under a second.
    public func prepare() async throws {
        _ = try await loadedManager()
    }

    public func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> String {
        try await run(audio, prompt: prompt).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Text plus word timings, grouped from FluidAudio's TDT token timings (SentencePiece pieces
    /// joined on their word-boundary marker). Times are seconds from the start of `audio`; padding
    /// a short clip only adds silence at the end, so it does not shift them.
    ///
    /// On audio that ends mid-word or in silence after speech (every live pass), the TDT decoder
    /// babbles: "or four or four", "Or exactly for example", each word starting with a piece it
    /// gave almost no probability. Those words are left out (the text is the words kept), except
    /// dictionary terms, whose boosted pieces score low too.
    public func transcribeTimed(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> TimedTranscription {
        let result = try await run(audio, prompt: prompt)
        let keep = Set(vocabulary.map(Self.squash))
        let words = Self.words(from: result.tokenTimings ?? [], keepingTerms: keep)
        return TimedTranscription(text: words.map(\.text).joined(separator: " "), words: words)
    }

    /// A first piece below this probability marks a word the decoder made up.
    static let babbleConfidence: Float = 0.05

    /// FluidAudio's token timings grouped into words, without the decoder's babble. A piece without
    /// a boundary marker continues the current word (sub-words and trailing punctuation).
    static func words(from tokens: [TokenTiming], keepingTerms terms: Set<String> = []) -> [TimedWord] {
        var pieces: [[TokenTiming]] = []
        for t in tokens {
            if isWordBoundary(t.token) || pieces.isEmpty { pieces.append([t]) } else { pieces[pieces.count - 1].append(t) }
        }
        let words = pieces.map { buildWordTimings(from: $0).first }
        var out: [TimedWord] = []
        for (i, piece) in pieces.enumerated() {
            guard let word = words[i] else { continue }
            if piece[0].confidence < babbleConfidence {
                // A term the decoder split ("Exo" "watt") scores low on its first piece too.
                func at(_ j: Int) -> String { j >= 0 && j < words.count ? (words[j].map { squash($0.word) } ?? "") : "" }
                let w = at(i)
                if !terms.contains(w), !terms.contains(at(i - 1) + w), !terms.contains(w + at(i + 1)) { continue }
            }
            out.append(TimedWord(text: word.word, start: word.startTime, end: word.endTime))
        }
        return out
    }

    /// Lower case, letters and digits only: "Exo-Watt." and "exowatt" are the same term.
    static func squash(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    private func run(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> ASRResult {
        let mgr = try await loadedManager()
        let terms = config.useVocabulary ? prompt.terms : []
        if terms != vocabulary {
            // Set before transcribing, never during: FluidAudio restarts the match state per window.
            await mgr.setCustomVocabulary(terms.map { CustomVocabularyTerm(text: $0) })
            vocabulary = terms
        }
        var samples = audio.samples
        // FluidAudio rejects clips under 0.3 s; a quick tap of the hotkey can make one.
        let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: AudioBuffer16k.sampleRate)
        if samples.count < minimum { samples += [Float](repeating: 0, count: minimum - samples.count) }
        var state = TdtDecoderState.make(decoderLayers: await mgr.decoderLayerCount)
        return try await mgr.transcribe(samples, decoderState: &state)
    }

    /// Downloads (and Neural-Engine-compiles) the model without keeping it loaded.
    public static func download(modelsDir: URL = Paths.modelsDir, progress: EngineProgressHandler? = nil) async throws {
        try Paths.ensureDirectory(modelsDir)
        _ = try await AsrModels.download(to: modelDirectory(in: modelsDir), version: .v3,
                                         progressHandler: fluidProgress(progress))
    }

    /// Installs a model folder that is already on disk (for example one fetched with
    /// `hf download FluidInference/parakeet-tdt-0.6b-v3-coreml`). APFS clones the files, so this is
    /// instant and takes no extra space.
    public static func install(from source: URL, modelsDir: URL = Paths.modelsDir) throws {
        let target = modelDirectory(in: modelsDir)
        let fm = FileManager.default
        if target.standardizedFileURL.path == source.standardizedFileURL.path { return }
        try Paths.ensureDirectory(modelsDir)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let names = try fm.contentsOfDirectory(atPath: source.path)
            .filter { $0.hasSuffix(".mlmodelc") || $0.hasSuffix(".json") }
        for name in names {
            let dst = target.appendingPathComponent(name)
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.copyItem(at: source.appendingPathComponent(name), to: dst)
        }
        guard AsrModels.modelsExist(at: target, version: .v3) else {
            throw UtterError.engineUnavailable(
                "\(source.path) is not a complete Parakeet TDT 0.6B v3 Core ML model (needs Preprocessor, "
                    + "Encoder, Decoder and JointDecisionv3 .mlmodelc plus parakeet_vocab.json)")
        }
    }

    private func loadedManager() async throws -> AsrManager {
        if let manager { return manager }
        if let loading { return try await loading.value }
        let dir = modelDirectory, report = progress
        // Loading/ready lines come from EngineRegistry; this reports the download and Core ML steps.
        let task = Task<AsrManager, Error> {
            let handler = Self.fluidProgress(report)
            let models: AsrModels
            if AsrModels.modelsExist(at: dir, version: .v3) {
                models = try await AsrModels.load(from: dir, version: .v3, progressHandler: handler)
            } else {
                try Paths.ensureDirectory(dir.deletingLastPathComponent())
                report?(EngineProgress(engine: "parakeet", phase: .downloading, fraction: 0,
                                       detail: "Downloading Parakeet (about 460 MB)"))
                models = try await AsrModels.downloadAndLoad(to: dir, version: .v3, progressHandler: handler)
            }
            let mgr = AsrManager(config: .default)
            try await mgr.loadModels(models)
            return mgr
        }
        loading = task
        defer { loading = nil }
        let mgr = try await task.value
        manager = mgr
        return mgr
    }

    private static func fluidProgress(_ report: EngineProgressHandler?) -> ProgressHandler? {
        guard let report else { return nil }
        return { p in
            switch p.phase {
            case .listing:
                report(EngineProgress(engine: "parakeet", phase: .downloading, fraction: p.fractionCompleted,
                                      detail: "Looking up Parakeet model files"))
            case .downloading(let done, let total):
                guard total > 0 else { return }                // 0/0 means the files are cached
                report(EngineProgress(engine: "parakeet", phase: .downloading, fraction: p.fractionCompleted,
                                      detail: "Downloading Parakeet (\(done)/\(total) files)"))
            case .compiling(let name):
                guard !name.isEmpty else { return }
                report(EngineProgress(engine: "parakeet", phase: .compiling,
                                      detail: "Loading \(name) on the Neural Engine (the first load compiles it: up to ~35 s)"))
            }
        }
    }
}
