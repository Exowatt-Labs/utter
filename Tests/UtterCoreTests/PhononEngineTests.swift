import Foundation
import Testing
@testable import UtterCore

/// Offline checks, plus a real-model run when UTTER_PHONON_MODEL points at a Phonon-2-CoreML folder
/// (`hf download FermionResearch/Phonon-2-CoreML`). The model run uses the three clips and expected
/// texts that ship in the folder (ci/). The first run in a new test binary compiles the encoder for
/// the Neural Engine, about three minutes.
@Suite struct PhononEngineTests {
    static let model = ProcessInfo.processInfo.environment["UTTER_PHONON_MODEL"].map { URL(fileURLWithPath: $0) }

    @Test func picksTheSmallestFunctionThatHoldsTheAudio() {
        #expect(PhononEngine.function(forSeconds: 0.3) == 5)
        #expect(PhononEngine.function(forSeconds: 4.9) == 5)
        #expect(PhononEngine.function(forSeconds: 4.99) == 10)
        #expect(PhononEngine.function(forSeconds: 9.5) == 10)
        #expect(PhononEngine.function(forSeconds: 12) == 15)
        #expect(PhononEngine.function(forSeconds: 14.9) == 15)
        #expect(PhononEngine.function(forSeconds: 15) == 15)      // cut into windows
        #expect(PhononEngine.function(forSeconds: 600) == 15)
        #expect(PhononEngine.seconds(inPhase: "loading enc_10s") == 10)
        #expect(PhononEngine.seconds(inPhase: "loaded enc_5s") == 5)
        #expect(PhononEngine.seconds(inPhase: "compiling") == nil)
    }

    @Test func notInstalledAndDefault() async throws {
        let models = try scratchDir()
        defer { try? FileManager.default.removeItem(at: models) }
        #expect(Config().engine.active == "parakeet")
        #expect(!PhononEngine.isInstalled(in: models))
        let engine = PhononEngine(modelsDir: models)
        #expect(!engine.canTranscribe(seconds: 1))
        #expect(engine.stage == "compiling 1/3")
        #expect(engine.loadSteps.isEmpty)
        var phononActive = Config(); phononActive.engine.active = "phonon"
        let info = try #require(await EngineRegistry(config: phononActive, modelsDir: models).list().first)
        #expect(info.id == "phonon" && info.active && info.model == "Phonon-2" && info.status == "not downloaded")
    }

    @Test func installRefusesAnIncompleteFolder() throws {
        let models = try scratchDir(), source = try scratchDir()
        defer { for d in [models, source] { try? FileManager.default.removeItem(at: d) } }
        try Data("{}".utf8).write(to: source.appendingPathComponent("manifest.json"))
        #expect(throws: UtterError.self) { try ModelManager(modelsDir: models).installPhonon(from: source) }
        #expect(!PhononEngine.isInstalled(in: models))
    }

    @Test(.enabled(if: model != nil, "set UTTER_PHONON_MODEL to a Phonon-2-CoreML folder"), .timeLimit(.minutes(10)))
    func transcribesWithWordTimings() async throws {
        let source = try #require(Self.model)
        let models = try scratchDir()
        defer { try? FileManager.default.removeItem(at: models) }
        try ModelManager(modelsDir: models).installPhonon(from: source)   // sha256-checked, cloned
        #expect(PhononEngine.isInstalled(in: models))

        let engine = PhononEngine(modelsDir: models)
        let t0 = Date()
        try await engine.prepare()
        print(String(format: "[phonon] prepare %.1f s: ", Date().timeIntervalSince(t0))
              + engine.loadSteps.map { "\($0.step) \($0.ms) ms" }.joined(separator: ", "))
        #expect(engine.stage == "ready")
        #expect(engine.loadSteps.map(\.step) == ["Core ML package", "5 s encoder", "10 s encoder", "15 s encoder"])
        #expect(engine.canTranscribe(seconds: 30))

        let expected = try JSONDecoder().decode([String: String].self,
                                                from: Data(contentsOf: source.appendingPathComponent("ci/expected_texts.json")))
        var long: [Float] = []
        for (name, want) in expected.sorted(by: { $0.key < $1.key }) {
            let audio = try AudioBuffer16k(contentsOf: source.appendingPathComponent("ci/clips/\(name).flac"))
            let t = Date()
            let r = try await engine.transcribeTimed(audio, prompt: .none)
            print(String(format: "[phonon] %@ %.1f s audio in %.1f ms: %@", name, audio.seconds, Date().timeIntervalSince(t) * 1000, r.text))
            #expect(r.text == want)
            #expect(r.words.map(\.text).joined(separator: " ") == r.text)
            #expect(zip(r.words, r.words.dropFirst()).allSatisfy { $0.end <= $1.start + 0.001 })
            #expect(r.words.allSatisfy { 0 <= $0.start && $0.start <= $0.end && $0.end <= audio.seconds + 0.001 })
            long += audio.samples + [Float](repeating: 0, count: AudioBuffer16k.sampleRate / 2)
        }

        // Longer than one window: cut at the pauses, words in order across the cuts.
        let audio = AudioBuffer16k(samples: long)
        #expect(audio.seconds > 15)
        let r = try await engine.transcribeTimed(audio, prompt: .none)
        #expect(r.text.hasPrefix("He hoped there would be stew for dinner"))
        #expect(r.text.contains("After early nightfall the yellow lamps"))
        #expect(r.text.hasSuffix("through the responses."))
        #expect(zip(r.words, r.words.dropFirst()).allSatisfy { $0.start <= $1.start })
        #expect((r.words.last?.end ?? 0) <= audio.seconds + 0.001)

        // Through the registry: phonon is the default and records itself.
        let registry = EngineRegistry(config: Config(), modelsDir: models)
        try await registry.prepare()
        let out = try await registry.transcribe(audio, prompt: .none)
        #expect(out == .init(text: r.text, engine: "phonon", model: "Phonon-2"))
        #expect(try await registry.transcribeTimed(audio, prompt: .none) == r)
        #expect(try await registry.engine() is any TimedSTTEngine)
        #expect(await registry.loadSteps("phonon").count == 4)
    }

    private func scratchDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("utter-phonon-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
