import XCTest
@testable import UtterCore

final class SmokeTests: XCTestCase {
    func testTranscriptRoundTrip() throws {
        let t = Transcript(rawText: "hello world", finalText: "Hello world.",
                           corrections: [Correction(from: "hello", to: "Hello", kind: .manual)],
                           engine: "whisper", model: "large-v3-turbo", audioMs: 1200, latencyMs: 300)
        let data = try UtterJSON.encoder().encode(t)
        XCTAssertEqual(try UtterJSON.decoder().decode(Transcript.self, from: data), t)
    }
}
