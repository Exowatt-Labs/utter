import Foundation

/// Keeps history under `retentionDays` and `maxBytes`. Scaffold stub, owned by the store worker.
public actor Retention {
    public struct Result: Codable, Sendable, Equatable {
        public var deletedRows: Int
        public var databaseBytes: Int64
        public var vacuumed: Bool

        public init(deletedRows: Int, databaseBytes: Int64, vacuumed: Bool) {
            self.deletedRows = deletedRows
            self.databaseBytes = databaseBytes
            self.vacuumed = vacuumed
        }
    }

    public let db: Database

    public init(db: Database) {
        self.db = db
    }

    public func prune(maxAgeDays: Int, maxBytes: Int64) async throws -> Result {
        throw UtterError.notImplemented("Retention.prune")
    }
}
