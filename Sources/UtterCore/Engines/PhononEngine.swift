import Foundation
import PhononCoreML

/// Phonon-2 (FermionResearch/Phonon-2-CoreML, derived from NVIDIA Parakeet TDT 0.6B v3 with a
/// five-value palettized encoder) on the Neural Engine through phonon-coreml. A few seconds of
/// speech take about 10 ms once the model is loaded, and every word comes with its timing. There
/// is no decode-time vocabulary, so the dictionary works only through the corrector that runs next.
///
/// The encoder is one Core ML package with a function per window length. Utter loads the 5, 10 and
/// 15 s functions: audio up to 14.9 s is one window of the smallest function that holds it, longer
/// audio is cut into windows of up to 15 s at pauses (overlapped by 2 s where there is no pause) and
/// the words are joined. The first load of a function in a program compiles it for the Neural
/// Engine, about a minute each; macOS keeps the result, so later launches load in under a second.
/// `prepare()` therefore loads the 5 s function first and then the others, and
/// `canTranscribe(seconds:)` says what is usable in the meantime (EngineRegistry hands longer
/// audio to parakeet until then).
public final class PhononEngine: TimedSTTEngine, @unchecked Sendable {
    public let id = "phonon"
    public static let modelName = "Phonon-2"
    /// The encoder functions Utter loads, in this order (seconds). The package also has a 35 s
    /// function; dictation does not need it, and each function costs a compile on first launch.
    public static let functions = [5, 10, 15]
    /// Longer audio is cut into windows. Just under 15 s: a clip of exactly 15 s is a frame or two
    /// longer than the 15 s function.
    static let singleShotMaxSeconds = 14.9

    public let modelDirectory: URL
    private let modelsDir: URL
    private let progress: EngineProgressHandler?
    /// Transcriptions run here, off Swift's cooperative pool; loads block for minutes on first
    /// launch, so they run on their own threads.
    private let queue = DispatchQueue(label: "utter.phonon", qos: .userInitiated)

    // Guarded by `lock`.
    private let lock = NSLock()
    private var transcriber: Transcriber?
    private var firstLoad: Task<Transcriber, Error>?
    private var restLoad: Task<Void, Error>?
    private var loadedCount = 0
    private var downloadFraction: Double?

    public init(modelsDir: URL = Paths.modelsDir, progress: EngineProgressHandler? = nil) {
        self.modelsDir = modelsDir
        self.modelDirectory = ModelManager(modelsDir: modelsDir).phononModelDir
        self.progress = progress
    }

    /// Every model file is on disk with the expected size (no load).
    public static func isInstalled(in modelsDir: URL = Paths.modelsDir) -> Bool {
        ModelManager(modelsDir: modelsDir).isPhononInstalled
    }

    /// Downloads the model if it is missing, then loads every encoder function: the 5 s one first,
    /// so short dictations can use Phonon while the others still compile.
    public func prepare() async throws {
        let tr = try await loadedTranscriber()
        try await loadRest(tr)
    }

    /// True when a loaded encoder function can take `seconds` of audio right now.
    public func canTranscribe(seconds: Double) -> Bool {
        guard let tr = lock.withLock({ transcriber }) else { return false }
        let need = Self.function(forSeconds: seconds)
        return tr.loadedFunctions.contains { $0 >= need }
    }

    /// `downloading 40%`, `compiling 2/3` (the function being loaded; on first launch that is a
    /// Neural Engine compile) or `ready`.
    public var stage: String {
        lock.withLock {
            if let f = downloadFraction { return "downloading \(Int(f * 100))%" }
            if loadedCount >= Self.functions.count { return "ready" }
            return "compiling \(loadedCount + 1)/\(Self.functions.count)"
        }
    }

    /// How long each step of the load took, for `utter engine prepare`.
    public var loadSteps: [EngineStep] {
        guard let tr = lock.withLock({ transcriber }) else { return [] }
        var steps = [EngineStep(step: "Core ML package", ms: Self.ms(tr.compileSeconds))]
        for f in Self.functions {
            if let s = tr.functionLoadSeconds[f] { steps.append(EngineStep(step: "\(f) s encoder", ms: Self.ms(s))) }
        }
        return steps
    }

    public func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> String {
        try await transcribeTimed(audio, prompt: prompt).text
    }

    /// Text plus word timings in seconds from the start of `audio`. `prompt` is unused.
    public func transcribeTimed(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> TimedTranscription {
        let tr = try await loadedTranscriber()
        let seconds = Double(audio.samples.count) / Double(AudioBuffer16k.sampleRate)
        // On first launch the function this audio needs may still be compiling: wait for it rather
        // than have the library compile it a second time.
        while !canTranscribe(seconds: seconds), lock.withLock({ restLoad != nil }) {
            try await Task.sleep(for: .milliseconds(200))
        }
        let samples = audio.samples
        let t = try await run(on: queue) { try tr.transcribe(samples) }
        return TimedTranscription(text: t.text, words: t.words.map { TimedWord(text: $0.text, start: $0.start, end: $0.end) })
    }

    /// The encoder function (seconds) for `seconds` of audio: the smallest that holds one window
    /// (the library adds 20 ms of frames), or the largest for audio cut into windows.
    static func function(forSeconds seconds: Double) -> Int {
        guard seconds <= singleShotMaxSeconds else { return functions.last! }
        return functions.first { Double($0) >= seconds + 0.02 } ?? functions.last!
    }

    // MARK: - Loading

    /// The transcriber with the 5 s function loaded. Concurrent callers share one load; a failed
    /// load is tried again by the next caller.
    private func loadedTranscriber() async throws -> Transcriber {
        let task: Task<Transcriber, Error> = lock.withLock {
            if let firstLoad { return firstLoad }
            let t = Task { try await self.load() }
            firstLoad = t
            return t
        }
        do {
            return try await task.value
        } catch {
            lock.withLock { if firstLoad == task { firstLoad = nil } }
            throw error
        }
    }

    /// Loads the 10 and 15 s functions after the 5 s one (a no-op once they are loaded).
    private func loadRest(_ tr: Transcriber) async throws {
        let task: Task<Void, Error> = lock.withLock {
            if let restLoad { return restLoad }
            let t = Task {
                try await self.run(on: .global(qos: .userInitiated)) { try tr.preloadAllFunctions() }
                try await self.run(on: self.queue) { for f in Self.functions.dropFirst() { try Self.warmUp(tr, function: f) } }
            }
            restLoad = t
            return t
        }
        do {
            try await task.value
        } catch {
            lock.withLock { if restLoad == task { restLoad = nil } }
            throw error
        }
    }

    private func load() async throws -> Transcriber {
        let models = ModelManager(modelsDir: modelsDir)
        if !models.isPhononInstalled {
            let report = progress
            report?(EngineProgress(engine: id, phase: .downloading, fraction: 0, detail: "Downloading Phonon-2 (about 345 MB)"))
            lock.withLock { downloadFraction = 0 }
            defer { lock.withLock { downloadFraction = nil } }
            try await models.downloadPhonon { [self] f in
                lock.withLock { downloadFraction = f }
                report?(EngineProgress(engine: "phonon", phase: .downloading, fraction: f, detail: "Downloading Phonon-2"))
            }
        }
        return try await run(on: .global(qos: .userInitiated)) { try self.makeTranscriber() }
    }

    /// Blocks: compiles the package on first use on this Mac and loads the 5 s function (a Neural
    /// Engine compile the first time a program loads it).
    private func makeTranscriber() throws -> Transcriber {
        var o = Transcriber.Options()
        o.functions = Self.functions.map(Double.init)
        o.eagerFunctions = [Double(Self.functions[0])]
        o.singleShotMaxSeconds = Self.singleShotMaxSeconds
        o.progress = { [weak self] phase, _ in self?.loadProgressed(phase) }
        let tr = try Transcriber(bundle: modelDirectory, options: o)
        try Self.warmUp(tr, function: Self.functions[0])
        lock.withLock { transcriber = tr }
        return tr
    }

    /// The first prediction on a freshly loaded function costs about 60 ms more than the rest, so
    /// run one on faint noise (an all-zero buffer is skipped without running the model).
    static func warmUp(_ tr: Transcriber, function: Int) throws {
        let n = (function - 1) * AudioBuffer16k.sampleRate
        _ = try tr.transcribe((0..<n).map { Float($0 % 7 - 3) * 0.0003 })
    }

    /// The library's load phases: "compiling", "compiled", "loading enc_5s", "loaded enc_5s", ...
    private func loadProgressed(_ phase: String) {
        let n = Self.functions.count
        if phase == "compiling" {
            progress?(EngineProgress(engine: id, phase: .compiling,
                                     detail: "Compiling the Phonon-2 model (once per Mac)"))
        } else if phase.hasPrefix("loading "), let s = Self.seconds(inPhase: phase), let i = Self.functions.firstIndex(of: s) {
            progress?(EngineProgress(engine: id, phase: .compiling,
                                     detail: "Loading Phonon's \(s) s encoder (\(i + 1)/\(n)); the first launch compiles it for the Neural Engine, about a minute"))
        } else if phase.hasPrefix("loaded ") {
            lock.withLock { loadedCount = min(n, loadedCount + 1) }
        }
    }

    /// "loading enc_10s" -> 10.
    static func seconds(inPhase phase: String) -> Int? {
        guard let name = phase.split(separator: " ").last, name.hasSuffix("s") else { return nil }
        return Int(name.dropLast().drop { !$0.isNumber })
    }

    private func run<T>(on q: DispatchQueue, _ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            q.async { cont.resume(with: Result { try work() }) }
        }
    }

    private static func ms(_ seconds: Double) -> Int { Int((seconds * 1000).rounded()) }
}

// PhononEngine runs one transcription at a time (on its queue); the only other use is loading
// functions, which the library does under its own lock.
extension Transcriber: @retroactive @unchecked Sendable {}
