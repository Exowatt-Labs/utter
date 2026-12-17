import Foundation

/// `POST {baseURL}/audio/transcriptions` on any OpenAI-compatible server. Opt-in only.
/// Scaffold stub, owned by engines-alt.
public final class OpenAICompatibleEngine: STTEngine, @unchecked Sendable {
    public let id = "openai"
    public let config: Config.Engine.OpenAI

    public init(config: Config.Engine.OpenAI) {
        self.config = config
    }

    public func prepare() async throws {}

    public func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> String {
        throw UtterError.notImplemented("OpenAICompatibleEngine.transcribe")
    }
}
