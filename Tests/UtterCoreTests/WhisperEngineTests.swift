import Foundation
import Testing
@testable import UtterCore

@Suite struct WhisperEngineTests {
    @Test func missingModelIsEngineUnavailable() async {
        let e = WhisperEngine(config: .init(), modelURL: URL(fileURLWithPath: "/nonexistent/ggml-x.bin"))
        do {
            try await e.prepare()
            Issue.record("prepare should throw")
        } catch let UtterError.engineUnavailable(msg) {
            #expect(msg.contains("utter engine download"))
        } catch {
            Issue.record("unexpected \(error)")
        }
        #expect(!e.isLoaded)
        #expect(WhisperEngine.performanceCores > 0)
        #expect(WhisperEngine.libraryVersion == "1.9.6")
    }

    /// The model installed under the models dir, or `UTTER_WHISPER_MODEL`.
    static var modelURL: URL {
        ProcessInfo.processInfo.environment["UTTER_WHISPER_MODEL"].map { URL(fileURLWithPath: $0) }
            ?? ModelManager().whisperModelURL("large-v3-turbo")
    }

    /// Speaks a sentence with `say` and checks the transcript. Runs only where the model is present.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: WhisperEngineTests.modelURL.path)))
    func transcribesSpeech() async throws {
        let aiff = FileManager.default.temporaryDirectory.appendingPathComponent("utter-say-\(UUID().uuidString).aiff")
        defer { try? FileManager.default.removeItem(at: aiff) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", aiff.path, "The quick brown fox jumps over the lazy dog."]
        try say.run()
        say.waitUntilExit()
        try #require(say.terminationStatus == 0)

        let e = WhisperEngine(config: .init(), modelURL: Self.modelURL)
        try await e.prepare()
        #expect(e.isLoaded)
        let audio = try AudioBuffer16k(contentsOf: aiff)
        let text = try await e.transcribe(audio, prompt: PromptHints(terms: ["fox"], text: "fox, dog."))
        #expect(text.lowercased().contains("quick brown fox"), "\(text)")
        #expect(text.lowercased().contains("lazy dog"), "\(text)")
        #expect(try await e.transcribe(AudioBuffer16k(samples: []), prompt: .none) == "")
        e.unload()
        #expect(!e.isLoaded)
    }
}
