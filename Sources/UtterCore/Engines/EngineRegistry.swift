import Foundation

/// Builds engines from config and keeps the active one warm. Scaffold stub, owned by engines-alt.
public actor EngineRegistry {
    public struct Info: Codable, Sendable, Equatable {
        public var id: String
        public var model: String
        public var installed: Bool
        public var active: Bool
        /// True when the engine sends audio off the Mac.
        public var remote: Bool

        public init(id: String, model: String, installed: Bool, active: Bool, remote: Bool) {
            self.id = id
            self.model = model
            self.installed = installed
            self.active = active
            self.remote = remote
        }
    }

    private var config: Config
    private var cache: [String: any STTEngine] = [:]

    public init(config: Config) {
        self.config = config
    }

    /// Replaces the config; engines whose settings changed are rebuilt on next use.
    public func update(config: Config) {
        if config.engine != self.config.engine { cache.removeAll() }
        self.config = config
    }

    public func list() -> [Info] {
        let models = ModelManager()
        return [
            Info(id: "whisper", model: config.engine.whisper.model,
                 installed: models.isInstalled(whisperModel: config.engine.whisper.model),
                 active: config.engine.active == "whisper", remote: false),
            Info(id: "parakeet", model: "parakeet-tdt-0.6b-v3", installed: false,
                 active: config.engine.active == "parakeet", remote: false),
            Info(id: "openai", model: config.engine.openai.model, installed: !config.engine.openai.baseURL.isEmpty,
                 active: config.engine.active == "openai", remote: true),
        ]
    }

    /// The engine `id` (default: the active one), created on first use.
    public func engine(_ id: String? = nil) throws -> any STTEngine {
        let id = id ?? config.engine.active
        if let e = cache[id] { return e }
        let e: any STTEngine
        switch id {
        case "whisper":
            e = WhisperEngine(config: config.engine.whisper,
                              modelURL: ModelManager().whisperModelURL(config.engine.whisper.model))
        case "parakeet":
            e = ParakeetEngine(config: config.engine.parakeet)
        case "openai":
            e = OpenAICompatibleEngine(config: config.engine.openai)
        default:
            throw UtterError.engineUnavailable("unknown engine \(id); use one of \(Config.Engine.ids.joined(separator: ", "))")
        }
        cache[id] = e
        return e
    }
}
