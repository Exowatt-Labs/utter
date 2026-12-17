import Foundation

/// FluidAudio Parakeet (Core ML) with vocabulary boosting. Scaffold stub, owned by engines-alt.
public final class ParakeetEngine: STTEngine, @unchecked Sendable {
    public let id = "parakeet"
    public let config: Config.Engine.Parakeet

    public init(config: Config.Engine.Parakeet) {
        self.config = config
    }

    public func prepare() async throws {
        throw UtterError.notImplemented("ParakeetEngine.prepare")
    }

    public func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> String {
        throw UtterError.notImplemented("ParakeetEngine.transcribe")
    }
}
