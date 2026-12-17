import Foundation
import Testing
@testable import UtterCore

// Swift Testing, not XCTest: the Command Line Tools ship only Testing.framework.
@Suite struct SmokeTests {
    @Test func transcriptRoundTrip() throws {
        // A date exact in both binary and ms: JSON dates carry ms, so Date() would not round-trip.
        let t = Transcript(createdAt: Date(timeIntervalSince1970: 1_700_000_000.25), rawText: "hello world", finalText: "Hello world.",
                           corrections: [Correction(from: "hello", to: "Hello", kind: .manual)],
                           engine: "whisper", model: "large-v3-turbo", audioMs: 1200, latencyMs: 300)
        let data = try UtterJSON.encoder().encode(t)
        #expect(try UtterJSON.decoder().decode(Transcript.self, from: data) == t)
    }
}
