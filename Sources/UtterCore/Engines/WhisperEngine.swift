import Foundation

/// whisper.cpp (CWhisper) with Metal. Scaffold stub, owned by the whisper worker.
public final class WhisperEngine: STTEngine, @unchecked Sendable {
    public let id = "whisper"
    public let config: Config.Engine.Whisper
    public let modelURL: URL

    public init(config: Config.Engine.Whisper, modelURL: URL) {
        self.config = config
        self.modelURL = modelURL
    }

    public func prepare() async throws {
        throw UtterError.notImplemented("WhisperEngine.prepare")
    }

    public func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> String {
        throw UtterError.notImplemented("WhisperEngine.transcribe")
    }
}
