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

/// Builds engines from config and keeps the active one warm. A config change that touches the
/// engines is applied only when no transcription is running (use `transcribe` here, not the
/// engine directly, so the registry knows), and the new active engine is warmed right away.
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
        /// `ready`, `loading`, `installed`, `not downloaded`, `not configured` or `failed: <why>`.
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
            case "whisper": installed = ModelManager(modelsDir: modelsDir).isInstalled(whisperModel: config.engine.whisper.model)
            case "parakeet": installed = ParakeetEngine.isInstalled(in: modelsDir)
            default: installed = !config.engine.openai.baseURL.isEmpty && !config.engine.openai.model.isEmpty
            }
            let status: String
            switch states[id] {
            case .ready: status = "ready"
            case .loading: status = "loading"
            case .failed(let why): status = "failed: \(why)"
            case nil: status = installed ? "installed" : (id == "openai" ? "not configured" : "not downloaded")
            }
            return Info(id: id, model: model(of: id), installed: installed, active: id == activeID,
                        remote: id == "openai", ready: states[id] == .ready, status: status)
        }
    }

    public func model(of id: String? = nil) -> String {
        switch id ?? activeID {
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
        return RegisteredEngine(id: id, registry: self)
    }

    /// The concrete engine for the current config, created on first use.
    private func instance(_ id: String) throws -> any STTEngine {
        if let e = cache[id] { return e }
        let e: any STTEngine
        switch id {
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
    }

    /// Transcribes with engine `id` (default: the active one), loading it first if needed.
    public func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints, engine id: String? = nil) async throws -> Transcription {
        let id = id ?? activeID
        let model = model(of: id)
        inFlight += 1
        defer {
            inFlight -= 1
            if inFlight == 0, let next = pending {
                pending = nil
                apply(next)
            }
        }
        try await prepare(id)
        let text = try await instance(id).transcribe(audio, prompt: prompt)
        return Transcription(text: text, engine: id, model: model)
    }

    /// Puts engine `id`'s model on disk: from a local file or folder when `source` is given
    /// (`utter engine download --from`), else from the internet.
    public func download(_ id: String, from source: URL? = nil) async throws {
        let relay = relay
        switch id {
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
        if old.engine.active != new.engine.active { warm() }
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
private struct RegisteredEngine: STTEngine {
    let id: String
    let registry: EngineRegistry

    func prepare() async throws { try await registry.prepare(id) }

    func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> String {
        try await registry.transcribe(audio, prompt: prompt, engine: id).text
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
