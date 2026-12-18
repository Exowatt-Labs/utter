import Foundation

/// A speech-to-text backend. Engines keep their model loaded after `prepare()`.
public protocol STTEngine: Sendable {
    /// `phonon`, `parakeet`, `whisper` or `openai`.
    var id: String { get }
    /// Loads and warms the model. Safe to call more than once.
    func prepare() async throws
    func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> String
}

/// Mono 16 kHz Float32 samples in [-1, 1].
public struct AudioBuffer16k: Sendable, Equatable {
    public static let sampleRate = 16_000

    public var samples: [Float]

    public init(samples: [Float]) {
        self.samples = samples
    }

    public var durationMs: Int { samples.count * 1000 / Self.sampleRate }

    public var seconds: Double { Double(samples.count) / Double(Self.sampleRate) }
}

/// Decode-time hints built from the dictionary (see PromptBuilder).
public struct PromptHints: Sendable, Equatable {
    /// Terms for vocabulary boosting (Parakeet) and the OpenAI prompt.
    public var terms: [String]
    /// The Whisper initial prompt.
    public var text: String

    public init(terms: [String] = [], text: String = "") {
        self.terms = terms
        self.text = text
    }

    public static let none = PromptHints()
}
