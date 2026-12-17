import Foundation

/// The voice clipboard: every transcript, searchable. Scaffold stub, owned by the store worker.
public actor TranscriptStore {
    public enum ExportFormat: String, Codable, Sendable, CaseIterable {
        case jsonl, md
    }

    public struct Page: Codable, Sendable {
        public var items: [Transcript]
        /// Pass back as `cursor` to get the next page; nil when there is none.
        public var nextCursor: String?

        public init(items: [Transcript], nextCursor: String?) {
            self.items = items
            self.nextCursor = nextCursor
        }
    }

    public let db: Database

    public init(db: Database) {
        self.db = db
    }

    public func insert(_ transcript: Transcript) async throws {
        throw UtterError.notImplemented("TranscriptStore.insert")
    }

    public func get(id: UUID) async throws -> Transcript? {
        throw UtterError.notImplemented("TranscriptStore.get")
    }

    /// Newest first.
    public func latest(limit: Int = 1) async throws -> [Transcript] {
        throw UtterError.notImplemented("TranscriptStore.latest")
    }

    /// Full-text search on final text (all rows when `query` is nil or empty), newest first.
    public func search(query: String?, since: Date?, until: Date?, app: String?, limit: Int, cursor: String?) async throws -> Page {
        throw UtterError.notImplemented("TranscriptStore.search")
    }

    /// Replaces final text and corrections (after a dictionary fix). Raw text never changes.
    public func updateFinal(id: UUID, finalText: String, corrections: [Correction]) async throws {
        throw UtterError.notImplemented("TranscriptStore.updateFinal")
    }

    /// Returns false when no row had that id.
    public func delete(id: UUID) async throws -> Bool {
        throw UtterError.notImplemented("TranscriptStore.delete")
    }

    public func export(format: ExportFormat, since: Date?, until: Date?) async throws -> String {
        throw UtterError.notImplemented("TranscriptStore.export")
    }
}
