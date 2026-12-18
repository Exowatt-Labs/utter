import Foundation

/// A word and where it sits in the audio that was transcribed, in seconds from the start of that
/// buffer.
public struct TimedWord: Sendable, Equatable { public var text: String; public var start: Double; public var end: Double; public init(text: String, start: Double, end: Double) { self.text = text; self.start = start; self.end = end } }

/// An engine's text plus its words with timings. `words` joined with spaces reads like `text`
/// (modulo spacing around punctuation).
public struct TimedTranscription: Sendable, Equatable { public var text: String; public var words: [TimedWord]; public init(text: String, words: [TimedWord]) { self.text = text; self.words = words } }

/// An engine that can say when each word was spoken. Live dictation uses the timings to cut the
/// audio after committed words, so every streaming pass stays short however long the dictation.
public protocol TimedSTTEngine: STTEngine { func transcribeTimed(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> TimedTranscription }
