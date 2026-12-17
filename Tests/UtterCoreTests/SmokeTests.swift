import Foundation
import Testing
@testable import UtterCore

@Test func transcriptRoundTrip() throws {
    let t = Transcript(rawText: "hello world", finalText: "Hello world.",
                       corrections: [Correction(from: "hello", to: "Hello", kind: .manual)],
                       engine: "whisper", model: "large-v3-turbo", audioMs: 1200, latencyMs: 300)
    let data = try UtterJSON.encoder().encode(t)
    #expect(try UtterJSON.decoder().decode(Transcript.self, from: data) == t)
}

@Test func wavRoundTrip() throws {
    let tone = AudioBuffer16k(samples: (0..<1600).map { sin(Float($0) * 0.1) * 0.5 })
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("utter-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: url) }
    try tone.wavData().write(to: url)
    let back = try AudioBuffer16k(contentsOf: url)
    #expect(back.samples.count == 1600)
    #expect(back.durationMs == 100)
    #expect(zip(back.samples, tone.samples).allSatisfy { abs($0 - $1) < 0.001 })
}

@Test func datesSurviveRoundTripsExactly() throws {
    for _ in 0..<200 {
        let t = Transcript(createdAt: Date(timeIntervalSinceNow: Double.random(in: -1e8...1e8)),
                           rawText: "a", finalText: "a", engine: "e", model: "m", audioMs: 1, latencyMs: 1)
        let back = try UtterJSON.decoder().decode(Transcript.self, from: UtterJSON.encoder().encode(t))
        #expect(back == t)
        // Microsecond storage (Postgres) also lands back on the same value.
        let micros = (t.createdAt.timeIntervalSince1970 * 1_000_000).rounded()
        #expect(Date(timeIntervalSince1970: micros / 1_000_000).roundedToMilliseconds() == t.createdAt)
        let term = DictionaryTerm(canonical: "x", createdAt: t.createdAt, updatedAt: Date())
        #expect(try UtterJSON.decoder().decode(DictionaryTerm.self, from: UtterJSON.encoder().encode(term)) == term)
    }
}
