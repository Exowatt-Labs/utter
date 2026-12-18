import Foundation

/// What a slow engine step is doing, for progress lines in the app, CLI and MCP.
public struct EngineProgress: Sendable, Equatable, Codable {
    public enum Phase: String, Sendable, Codable { case downloading, compiling, loading, ready, failed }
    public var engine: String
    public var phase: Phase
    /// 0...1 when known (downloads); nil while Core ML or Metal prepares the model.
    public var fraction: Double?
    public var detail: String

    public init(engine: String, phase: Phase, fraction: Double? = nil, detail: String) {
        self.engine = engine
        self.phase = phase
        self.fraction = fraction
        self.detail = detail
    }
}

public typealias EngineProgressHandler = @Sendable (EngineProgress) -> Void

/// One timed step of a model load, for `utter engine prepare`.
public struct EngineStep: Sendable, Equatable, Codable {
    public var step: String
    public var ms: Int

    public init(step: String, ms: Int) {
        self.step = step
        self.ms = ms
    }
}

/// An engine handle that may pass the work to another engine, and says which one transcribed.
/// EngineRegistry's handles are: phonon hands audio to parakeet while it compiles on first launch.
public protocol RoutedSTTEngine: STTEngine {
    func transcribeRouted(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> EngineRegistry.Transcription
}

/// Builds engines from config and keeps the active one warm. A config change that touches the
/// engines is applied only when no transcription is running (use `transcribe` here, not the
/// engine directly, so the registry knows), and the new active engine is warmed right away.
///
/// Phonon's first load in a program compiles its encoder for the Neural Engine (about three
/// minutes for all three functions; under a second afterwards). Until it is done, audio its loaded
/// functions cannot take goes to parakeet when that model is installed, and `list()` says so.
public actor EngineRegistry {
    public struct Info: Codable, Sendable, Equatable {
        public var id: String
        public var model: String
        /// The model is on disk (local engines) or the endpoint is configured (openai).
        public var installed: Bool
        public var active: Bool
        /// True when the engine sends audio off the Mac.
        public var remote: Bool
        /// Loaded and warm in this process.
        public var ready: Bool
        /// `ready`, `loading`, `installed`, `not downloaded`, `not configured` or `failed: <why>`;
        /// phonon says `compiling 1/3` or `downloading 40%` while it loads, plus `, using parakeet`
        /// while parakeet stands in.
        public var status: String

        public init(id: String, model: String, installed: Bool, active: Bool, remote: Bool,
                    ready: Bool = false, status: String = "") {
            self.id = id
            self.model = model
            self.installed = installed
            self.active = active
            self.remote = remote
            self.ready = ready
            self.status = status
        }
    }

    /// One transcription and which engine/model made it (for the Transcript record).
    public struct Transcription: Sendable, Equatable {
        public var text: String
        public var engine: String
        public var model: String
    }

    private enum LoadState: Equatable { case loading, ready, failed(String) }

    public private(set) var config: Config
    public let modelsDir: URL
    private let relay = ProgressRelay()
    private var cache: [String: any STTEngine] = [:]
    private var states: [String: LoadState] = [:]
    private var preparing: [String: Task<Void, Error>] = [:]
    /// Bumped when an engine is evicted, so a load that finishes afterwards is ignored.
    private var generation: [String: Int] = [:]
    private var inFlight = 0
    private var pending: Config?
    /// The latest hints each engine was given, reused by `keepWarm`.
    private var lastHints: [String: PromptHints] = [:]
    /// Requested engine id -> the engine that last served it (parakeet stands in for phonon while it compiles).
    private var servedBy: [String: String] = [:]
    private var lastUse = Date.distantPast

    public init(config: Config, modelsDir: URL = Paths.modelsDir, progress: EngineProgressHandler? = nil) {
        self.config = config
        self.modelsDir = modelsDir
        relay.handler = progress
    }

    public var activeID: String { config.engine.active }

    /// Where download and load progress goes (the app's status line, the CLI's stderr).
    public func setProgressHandler(_ handler: EngineProgressHandler?) {
        relay.handler = handler
    }

    /// Replaces the config. Engines whose settings changed are rebuilt on next use; switching the
    /// active engine unloads the others and warms the new one. Waits for an idle moment if a
    /// transcription is running.
    public func update(config: Config) {
        if inFlight > 0 {
            pending = config
            return
        }
        apply(config)
    }

    public func list() -> [Info] {
        Config.Engine.ids.map { id in
            let installed: Bool
            switch id {
            case "phonon": installed = PhononEngine.isInstalled(in: modelsDir)
            case "whisper": installed = ModelManager(modelsDir: modelsDir).isInstalled(whisperModel: config.engine.whisper.model)
            case "parakeet": installed = ParakeetEngine.isInstalled(in: modelsDir)
            default: installed = !config.engine.openai.baseURL.isEmpty && !config.engine.openai.model.isEmpty
            }
            var status: String
            switch states[id] {
            case .ready: status = "ready"
            case .loading: status = (cache[id] as? PhononEngine)?.stage ?? "loading"
            case .failed(let why): status = "failed: \(why)"
            case nil: status = installed ? "installed" : (id == "openai" ? "not configured" : "not downloaded")
            }
            if id == "phonon", id == activeID, states[id] != nil, states[id] != .ready, ParakeetEngine.isInstalled(in: modelsDir) {
                status += ", using parakeet"
            }
            return Info(id: id, model: model(of: id), installed: installed, active: id == activeID,
                        remote: id == "openai", ready: states[id] == .ready, status: status)
        }
    }

    public func model(of id: String? = nil) -> String {
        switch id ?? activeID {
        case "phonon": return PhononEngine.modelName
        case "whisper": return config.engine.whisper.model
        case "parakeet": return ParakeetEngine.modelName
        default: return config.engine.openai.model
        }
    }

    /// Engine `id` (default: the active one). Calls on it go through the registry, so loads are
    /// shared, `list()` shows the real state, and config swaps wait for running transcriptions.
    public func engine(_ id: String? = nil) throws -> any STTEngine {
        let id = id ?? activeID
        guard Config.Engine.ids.contains(id) else {
            throw UtterError.engineUnavailable("unknown engine \(id); use one of \(Config.Engine.ids.joined(separator: ", "))")
        }
        if try instance(id) is any TimedSTTEngine { return RegisteredTimedEngine(id: id, registry: self) }
        return RegisteredEngine(id: id, registry: self)
    }

    /// The concrete engine for the current config, created on first use.
    private func instance(_ id: String) throws -> any STTEngine {
        if let e = cache[id] { return e }
        let e: any STTEngine
        switch id {
        case "phonon":
            let relay = relay
            e = PhononEngine(modelsDir: modelsDir, progress: { relay.send($0) })
        case "whisper":
            e = WhisperEngine(config: config.engine.whisper,
                              modelURL: ModelManager(modelsDir: modelsDir).whisperModelURL(config.engine.whisper.model))
        case "parakeet":
            let relay = relay
            e = ParakeetEngine(config: config.engine.parakeet, modelsDir: modelsDir, progress: { relay.send($0) })
        case "openai":
            e = OpenAICompatibleEngine(config: config.engine.openai)
        default:
            throw UtterError.engineUnavailable("unknown engine \(id); use one of \(Config.Engine.ids.joined(separator: ", "))")
        }
        cache[id] = e
        return e
    }

    /// Loads and warms engine `id` (default: the active one). Concurrent calls share one load.
    public func prepare(_ id: String? = nil) async throws {
        let id = id ?? activeID
        let e = try instance(id)
        if states[id] == .ready { return }
        if let running = preparing[id] { return try await running.value }
        let gen = generation[id, default: 0]
        let relay = relay, model = model(of: id)
        states[id] = .loading
        let task = Task<Void, Error> {
            let started = Date()
            relay.send(EngineProgress(engine: id, phase: .loading, detail: "Loading \(id) (\(model))"))
            try await e.prepare()
            relay.send(EngineProgress(engine: id, phase: .ready, fraction: 1,
                                      detail: String(format: "%@ ready in %.1f s", id, Date().timeIntervalSince(started))))
        }
        preparing[id] = task
        do {
            try await task.value
            if generation[id, default: 0] == gen { states[id] = .ready; preparing[id] = nil }
            dropStandIn()
        } catch {
            if generation[id, default: 0] == gen { states[id] = .failed(error.localizedDescription); preparing[id] = nil }
            relay.send(EngineProgress(engine: id, phase: .failed, detail: "\(id): \(error.localizedDescription)"))
            throw error
        }
    }

    /// Starts warming the active engine in the background (app launch, after a switch). A failure
    /// shows up in `list()` and is retried on the next transcription.
    public func warm() {
        let id = activeID
        Task { try? await self.prepare(id) }
        if id == "phonon" { Task { await self.warmStandIn() } }
    }

    /// Phonon loads in under a second once compiled. If it is still loading after a few seconds,
    /// this is a first launch: load parakeet (when installed) so long dictations need not wait.
    private func warmStandIn() async {
        try? await Task.sleep(for: .seconds(3))
        guard activeID == "phonon", states["phonon"] != .ready, ParakeetEngine.isInstalled(in: modelsDir) else { return }
        try? await prepare("parakeet")
    }

    /// What a dictation waits for before transcribing: the engine's load, except phonon's first
    /// launch, which goes on in the background while `transcribe` routes around it.
    public func prepareForUse(_ id: String? = nil) async throws {
        let id = id ?? activeID
        guard id == "phonon", states[id] != .ready else { return try await prepare(id) }
        startPreparing(id)
    }

    /// Transcribes with engine `id` (default: the active one), loading it first if needed.
    public func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints, engine id: String? = nil) async throws -> Transcription {
        let id = id ?? activeID
        let (text, used) = try await using(id, prompt, seconds: audio.seconds) { try await $0.transcribe(audio, prompt: prompt) }
        return Transcription(text: text, engine: used, model: model(of: used))
    }

    /// The engine that last ran a request for `id` (itself unless a stand-in served it).
    public func lastServed(for id: String) -> String { servedBy[id] ?? id }

    /// Text with word timings from engine `id`; throws when it has none.
    public func transcribeTimed(_ audio: AudioBuffer16k, prompt: PromptHints, engine id: String? = nil) async throws -> TimedTranscription {
        let id = id ?? activeID
        return try await using(id, prompt, seconds: audio.seconds) { e in
            guard let timed = e as? any TimedSTTEngine else {
                throw UtterError.engineUnavailable("\(e.id) gives no word timings")
            }
            return try await timed.transcribeTimed(audio, prompt: prompt)
        }.0
    }

    /// Runs the active engine once on a second of silence when it is loaded and has been idle for
    /// `idle` seconds. macOS pages out a model nobody touched for hours (a 1.6 GB Whisper model
    /// then takes seconds to come back on the next dictation); a pass every few minutes keeps it
    /// resident. Remote engines are skipped. The result is discarded; nothing is played.
    public func keepWarm(ifIdleFor idle: TimeInterval) async {
        let id = activeID
        guard id != "openai", states[id] == .ready, inFlight == 0, Date().timeIntervalSince(lastUse) >= idle else { return }
        // Faint noise rather than zeros: phonon skips an all-zero buffer without running its model.
        let quiet = AudioBuffer16k(samples: (0..<AudioBuffer16k.sampleRate).map { Float($0 % 7 - 3) * 0.0003 })
        _ = try? await transcribe(quiet, prompt: lastHints[id] ?? .none, engine: id)
    }

    /// Runs `work` on the engine that takes `seconds` of audio for `id` now (see `ready`), and
    /// says which one that was.
    private func using<T: Sendable>(_ id: String, _ prompt: PromptHints, seconds: Double,
                                    _ work: (any STTEngine) async throws -> T) async throws -> (T, String) {
        inFlight += 1
        defer {
            inFlight -= 1
            lastUse = Date()
            if inFlight == 0, let next = pending {
                pending = nil
                apply(next)
            }
            dropStandIn()
        }
        let used = try await ready(id, forSeconds: seconds)
        lastHints[used] = prompt
        servedBy[id] = used
        return (try await work(try instance(used)), used)
    }

    /// The engine that takes this audio now: `id`, loaded. While phonon is still loading, whichever
    /// is first able to: phonon (a loaded function holds the audio) or parakeet (installed and
    /// loaded). Both compile on the Neural Engine on a first launch, so neither always wins.
    /// Without parakeet, phonon waits for the function it needs.
    private func ready(_ id: String, forSeconds seconds: Double) async throws -> String {
        guard id == "phonon", states[id] != .ready else {
            try await prepare(id)
            return id
        }
        startPreparing(id)
        guard let phonon = try instance(id) as? PhononEngine, ParakeetEngine.isInstalled(in: modelsDir) else { return id }
        while !phonon.canTranscribe(seconds: seconds) {
            switch states["parakeet"] {
            case .ready?: return "parakeet"
            case .failed?: return id
            case nil: startPreparing("parakeet")
            case .loading?: break
            }
            if case .failed? = states[id] {
                try await prepare("parakeet")
                return "parakeet"
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        return id
    }

    private func startPreparing(_ id: String) {
        guard states[id] != .ready, preparing[id] == nil else { return }
        Task { try? await self.prepare(id) }
    }

    /// Parakeet only stood in while phonon compiled: free its memory once phonon is ready and idle.
    private func dropStandIn() {
        if activeID == "phonon", states["phonon"] == .ready, inFlight == 0, cache["parakeet"] != nil { evict("parakeet") }
    }

    /// How long each step of engine `id`'s load took (phonon; empty for the others).
    public func loadSteps(_ id: String) -> [EngineStep] {
        (cache[id] as? PhononEngine)?.loadSteps ?? []
    }

    /// Puts engine `id`'s model on disk: from a local file or folder when `source` is given
    /// (`utter engine download --from`), else from the internet.
    public func download(_ id: String, from source: URL? = nil) async throws {
        let relay = relay
        switch id {
        case "phonon":
            let models = ModelManager(modelsDir: modelsDir)
            if let source {
                try models.installPhonon(from: source)
            } else {
                try await models.downloadPhonon { f in
                    relay.send(EngineProgress(engine: id, phase: .downloading, fraction: f, detail: "Downloading Phonon-2"))
                }
            }
        case "whisper":
            let name = config.engine.whisper.model
            let models = ModelManager(modelsDir: modelsDir)
            if let source {
                _ = try models.install(whisperModel: name, from: source)
            } else {
                _ = try await models.download(whisperModel: name) { f in
                    relay.send(EngineProgress(engine: id, phase: .downloading, fraction: f, detail: "Downloading whisper \(name)"))
                }
            }
        case "parakeet":
            if let source {
                try ParakeetEngine.install(from: source, modelsDir: modelsDir)
            } else {
                try await ParakeetEngine.download(modelsDir: modelsDir, progress: { relay.send($0) })
            }
        case "openai":
            throw UtterError.engineUnavailable("openai has nothing to download; set engine.openai.baseURL and engine.openai.model")
        default:
            throw UtterError.engineUnavailable("unknown engine \(id); use one of \(Config.Engine.ids.joined(separator: ", "))")
        }
        if case .failed? = states[id] { states[id] = nil }
    }

    private func apply(_ new: Config) {
        let old = config
        config = new
        let changed: [String: Bool] = [
            "whisper": old.engine.whisper != new.engine.whisper,
            "parakeet": old.engine.parakeet != new.engine.parakeet,
            "openai": old.engine.openai != new.engine.openai,
        ]
        for id in Config.Engine.ids where changed[id] == true || (old.engine.active != new.engine.active && id != new.engine.active) {
            evict(id)
        }
        // A new active engine, or new settings for it (which evicted it): load it now, not on the
        // next dictation.
        if old.engine.active != new.engine.active || changed[new.engine.active] == true { warm() }
    }

    private func evict(_ id: String) {
        cache[id] = nil
        states[id] = nil
        preparing[id] = nil
        generation[id, default: 0] += 1
    }
}

/// What `EngineRegistry.engine(_:)` hands out: the engine's id, with the work routed through the
/// registry.
private struct RegisteredEngine: RoutedSTTEngine {
    let id: String
    let registry: EngineRegistry

    func prepare() async throws { try await registry.prepareForUse(id) }

    func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> String {
        try await registry.transcribe(audio, prompt: prompt, engine: id).text
    }

    func transcribeRouted(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> EngineRegistry.Transcription {
        try await registry.transcribe(audio, prompt: prompt, engine: id)
    }
}

/// `RegisteredEngine` for an engine with word timings.
private struct RegisteredTimedEngine: TimedSTTEngine, RoutedSTTEngine {
    let id: String
    let registry: EngineRegistry

    func prepare() async throws { try await registry.prepareForUse(id) }

    func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> String {
        try await registry.transcribe(audio, prompt: prompt, engine: id).text
    }

    func transcribeRouted(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> EngineRegistry.Transcription {
        try await registry.transcribe(audio, prompt: prompt, engine: id)
    }

    func transcribeTimed(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> TimedTranscription {
        try await registry.transcribeTimed(audio, prompt: prompt, engine: id)
    }
}

/// Lets engines built before `setProgressHandler` report to the current handler.
private final class ProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var _handler: EngineProgressHandler?

    var handler: EngineProgressHandler? {
        get { lock.withLock { _handler } }
        set { lock.withLock { _handler = newValue } }
    }

    func send(_ p: EngineProgress) { handler?(p) }
}
