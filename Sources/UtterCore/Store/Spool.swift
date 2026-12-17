import Foundation

/// Transcripts waiting for Postgres: one JSON Transcript per line in `Paths.spoolFile` (0600).
/// Scaffold stub, owned by the store worker.
public actor Spool {
    public let url: URL

    public init(url: URL = Paths.spoolFile) {
        self.url = url
    }

    public func append(_ transcript: Transcript) throws {
        throw UtterError.notImplemented("Spool.append")
    }

    /// Inserts every spooled transcript (ON CONFLICT DO NOTHING) and empties the spool.
    /// Returns how many lines were drained.
    public func drain(into store: TranscriptStore) async throws -> Int {
        throw UtterError.notImplemented("Spool.drain")
    }

    public func count() -> Int {
        0
    }
}
