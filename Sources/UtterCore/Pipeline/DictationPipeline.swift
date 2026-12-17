import Foundation

/// audio -> engine(prompt) -> corrector -> (optional LLM cleanup) -> Transcript, persisted (or
/// spooled) before the caller inserts it. Scaffold stub, owned by the app worker.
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

    public init(config: Config, engines: EngineRegistry, transcripts: TranscriptStore?, dictionary: DictionaryStore?, spool: Spool) {}

    public func run(_ audio: AudioBuffer16k, target: Target?) async throws -> Transcript {
        throw UtterError.notImplemented("DictationPipeline.run")
    }
}
