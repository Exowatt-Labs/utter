import Foundation
import Testing
@testable import UtterCore

private struct FakeEngine: STTEngine {
    let id: String
    let reply: String
    let seen: Seen

    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var _prompts: [PromptHints] = []
        private var _prepared = 0
        var prompts: [PromptHints] { lock.withLock { _prompts } }
        var prepared: Int { lock.withLock { _prepared } }
        func add(_ p: PromptHints) { lock.withLock { _prompts.append(p) } }
        func prepare() { lock.withLock { _prepared += 1 } }
    }

    func prepare() async throws { seen.prepare() }

    func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> String {
        seen.add(prompt)
        return reply
    }
}

/// A registry-style handle whose work another engine did (parakeet standing in for phonon).
private struct StandInEngine: RoutedSTTEngine {
    let id = "phonon"
    func prepare() async throws {}
    func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> String { "hello" }
    func transcribeRouted(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> EngineRegistry.Transcription {
        EngineRegistry.Transcription(text: "hello from parakeet", engine: "parakeet", model: "parakeet-tdt-0.6b-v3")
    }
}

/// Records what the pipeline asked it to keep, and when relative to the caller.
private actor FakeRecorder: TranscriptRecorder {
    var kept: [Transcript] = []
    let outcome: PersistOutcome

    init(outcome: PersistOutcome = .stored) { self.outcome = outcome }

    func record(_ transcript: Transcript) async -> PersistOutcome {
        kept.append(transcript)
        return outcome
    }
}

@Suite struct PipelineTests {
    /// One second of a 440 Hz tone: loud enough to count as speech.
    private let speech = AudioBuffer16k(samples: (0..<16_000).map { Float(sin(Double($0) * 2 * .pi * 440 / 16_000)) * 0.2 })

    private func terms() -> [DictionaryTerm] {
        [DictionaryTerm(canonical: "Kubernetes", heardAs: ["cooper netties"]),
         DictionaryTerm(canonical: "/deploy", kind: .command)]
    }

    @Test func runsEngineCorrectsAndPersistsBeforeReturning() async throws {
        let seen = FakeEngine.Seen()
        let recorder = FakeRecorder()
        let list = terms()
        let pipeline = DictationPipeline(
            config: Config(),
            engine: { id in FakeEngine(id: id, reply: "  ship it to cooper netties ", seen: seen) },
            terms: { list },
            recorder: recorder
        )
        let out = try await pipeline.process(speech, target: .init(bundleId: "com.example.editor", name: "Editor"))
        let t = out.transcript
        #expect(t.rawText == "ship it to cooper netties")
        #expect(t.engine == "parakeet")
        #expect(t.model == "parakeet-tdt-0.6b-v3")
        #expect(t.audioMs == 1000)
        #expect(t.appBundleId == "com.example.editor")
        #expect(t.appName == "Editor")
        #expect(t.latencyMs >= 0)
        #expect(out.persisted == .stored)
        // Persisted before the caller sees it.
        let kept = await recorder.kept
        #expect(kept.map(\.id) == [t.id])
        // The dictionary reached the engine as a prompt (phonon ignores it; parakeet uses it when it stands in).
        #expect(seen.prompts.first?.terms.contains("Kubernetes") == true)
        #expect(seen.prepared == 1)
    }

    @Test func recordsTheEngineThatDidTheWork() async throws {
        let pipeline = DictationPipeline(config: Config(), engine: { _ in StandInEngine() }, terms: { [] }, recorder: FakeRecorder())
        let t = try await pipeline.run(speech, target: nil)
        #expect(t.rawText == "hello from parakeet")
        #expect(t.engine == "parakeet" && t.model == "parakeet-tdt-0.6b-v3")
    }

    @Test func dictionaryOffSendsNoHintsAndKeepsRawText() async throws {
        let seen = FakeEngine.Seen()
        var config = Config()
        config.dictionary.enabled = false
        let pipeline = DictationPipeline(
            config: config,
            engine: { id in FakeEngine(id: id, reply: "cooper netties", seen: seen) },
            terms: { [DictionaryTerm(canonical: "Kubernetes", heardAs: ["cooper netties"])] },
            recorder: FakeRecorder()
        )
        let t = try await pipeline.run(speech, target: nil)
        #expect(t.finalText == "cooper netties")
        #expect(t.corrections.isEmpty)
        #expect(seen.prompts.first == PromptHints.none)
    }

    @Test func usePromptOffSendsNoHintsToWhisper() async throws {
        let seen = FakeEngine.Seen()
        var config = Config()
        config.engine.active = "whisper"
        config.engine.whisper.usePrompt = false
        let pipeline = DictationPipeline(
            config: config,
            engine: { id in FakeEngine(id: id, reply: "hello", seen: seen) },
            terms: { [DictionaryTerm(canonical: "Kubernetes")] },
            recorder: FakeRecorder()
        )
        _ = try await pipeline.run(speech, target: nil)
        #expect(seen.prompts.first == PromptHints.none)
    }

    @Test func silenceAndTapsNeverReachTheEngine() async throws {
        let seen = FakeEngine.Seen()
        let recorder = FakeRecorder()
        let pipeline = DictationPipeline(
            config: Config(),
            engine: { id in FakeEngine(id: id, reply: "Thank you.", seen: seen) },
            terms: { [] },
            recorder: recorder
        )
        await #expect(throws: DictationError.noSpeech) {
            try await pipeline.run(AudioBuffer16k(samples: Array(repeating: 0, count: 32_000)), target: nil)
        }
        await #expect(throws: DictationError.noSpeech) {
            try await pipeline.run(AudioBuffer16k(samples: Array(repeating: 0.3, count: 1_600)), target: nil)
        }
        #expect(seen.prompts.isEmpty)
        #expect(await recorder.kept.isEmpty)
    }

    @Test func emptyEngineOutputIsNoSpeechAndNotKept() async throws {
        let recorder = FakeRecorder()
        let pipeline = DictationPipeline(
            config: Config(),
            engine: { id in FakeEngine(id: id, reply: "  \n", seen: .init()) },
            terms: { [] },
            recorder: recorder
        )
        await #expect(throws: DictationError.noSpeech) { try await pipeline.run(speech, target: nil) }
        #expect(await recorder.kept.isEmpty)
    }

    @Test func activeEngineAndSpoolOutcomeAreReported() async throws {
        var config = Config()
        config.engine.active = "openai"
        config.engine.openai.model = "some-model"
        let pipeline = DictationPipeline(
            config: config,
            engine: { id in FakeEngine(id: id, reply: "hi", seen: .init()) },
            terms: { [] },
            recorder: FakeRecorder(outcome: .spooled)
        )
        let out = try await pipeline.process(speech, target: nil)
        #expect(out.transcript.engine == "openai")
        #expect(out.transcript.model == "some-model")
        #expect(out.persisted == .spooled)
    }

    @Test func reloadPicksUpNewTerms() async throws {
        let seen = FakeEngine.Seen()
        let box = TermsBox()
        let pipeline = DictationPipeline(
            config: Config(),
            engine: { id in FakeEngine(id: id, reply: "hello", seen: seen) },
            terms: { box.terms },
            recorder: FakeRecorder()
        )
        _ = try await pipeline.run(speech, target: nil)
        box.terms = [DictionaryTerm(canonical: "Zanzibar")]
        await pipeline.reloadDictionary()
        _ = try await pipeline.run(speech, target: nil)
        #expect(seen.prompts.first?.terms.isEmpty == true)
        #expect(seen.prompts.last?.terms == ["Zanzibar"])
        #expect(await pipeline.termCount == 1)
    }

    @Test func mirrorFileIsReadWithoutPostgres() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("utter-pipeline-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mirror = dir.appendingPathComponent("dictionary.json")
        try UtterJSON.encoder(pretty: true).encode(terms()).write(to: mirror)
        let loaded = await DictationPipeline.loadTerms(mirror: mirror, store: nil)
        #expect(loaded.map(\.canonical) == ["Kubernetes", "/deploy"])
        let none = await DictationPipeline.loadTerms(mirror: dir.appendingPathComponent("missing.json"), store: nil)
        #expect(none.isEmpty)
    }
}

private final class TermsBox: @unchecked Sendable {
    var terms: [DictionaryTerm] = []
}
