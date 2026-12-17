import Foundation
import PostgresNIO

/// Keeps history inside `history.retentionDays` and `history.maxBytes`. Runs at app launch, hourly, and from
/// `utter db prune`.
public actor Retention {
    public struct Result: Codable, Sendable, Equatable {
        /// deletedByAge + deletedBySize.
        public var deletedRows: Int
        public var databaseBytes: Int64
        public var vacuumed: Bool
        public var deletedByAge: Int
        public var deletedBySize: Int

        public init(deletedRows: Int, databaseBytes: Int64, vacuumed: Bool, deletedByAge: Int = 0, deletedBySize: Int = 0) {
            self.deletedRows = deletedRows
            self.databaseBytes = databaseBytes
            self.vacuumed = vacuumed
            self.deletedByAge = deletedByAge
            self.deletedBySize = deletedBySize
        }
    }

    public let db: Database
    static let batch = 5_000
    static let vacuumThreshold = 10_000

    public init(db: Database) {
        self.db = db
    }

    /// Deletes rows older than `maxAgeDays`, then the oldest rows until the database fits in `maxBytes`.
    /// A value <= 0 turns that limit off.
    @discardableResult
    public func prune(maxAgeDays: Int, maxBytes: Int64) async throws -> Result {
        let client = try await db.client()
        var byAge = 0
        if maxAgeDays > 0 {
            while true {
                let n = try await Self.deleteCount(client, """
                    DELETE FROM transcripts WHERE id IN (
                      SELECT id FROM transcripts WHERE created_at < now() - make_interval(days => \(maxAgeDays)::int)
                      LIMIT \(Self.batch))
                    """)
                byAge += n
                if n < Self.batch { break }
            }
        }

        var bySize = 0
        var vacuumed = false
        var size = try await Self.databaseSize(client)
        if maxBytes > 0, size > maxBytes {
            // Deleted rows only free space for reuse; pg_database_size drops after VACUUM FULL. Aim 10% under the
            // cap so a full history doesn't trigger a table rewrite on every hourly run.
            let target = maxBytes - maxBytes / 10
            while size > target {
                let (tableBytes, rows) = try await Self.tableStats(client)
                if rows == 0 { break }
                let perRow = max(1, tableBytes / Int64(rows))
                var toDelete = Int(min(Int64(rows), (size - target + perRow - 1) / perRow))
                while toDelete > 0 {
                    let n = try await Self.deleteCount(client, """
                        DELETE FROM transcripts WHERE id IN (
                          SELECT id FROM transcripts ORDER BY created_at ASC, id ASC LIMIT \(min(toDelete, Self.batch)))
                        """)
                    if n == 0 { break }
                    bySize += n
                    toDelete -= n
                }
                try await client.query("VACUUM FULL transcripts")
                vacuumed = true
                size = try await Self.databaseSize(client)
            }
        }
        if !vacuumed, byAge + bySize > Self.vacuumThreshold {
            try await client.query("VACUUM (ANALYZE) transcripts")
            vacuumed = true
            size = try await Self.databaseSize(client)
        }
        return Result(deletedRows: byAge + bySize, databaseBytes: size, vacuumed: vacuumed,
                      deletedByAge: byAge, deletedBySize: bySize)
    }

    static func databaseSize(_ client: PostgresClient) async throws -> Int64 {
        for try await size in try await client.query("SELECT pg_database_size(current_database())").decode(Int64.self) {
            return size
        }
        return 0
    }

    static func tableStats(_ client: PostgresClient) async throws -> (bytes: Int64, rows: Int) {
        let rows = try await client.query(
            "SELECT pg_total_relation_size('transcripts'), count(*) FROM transcripts").decode((Int64, Int).self)
        for try await stats in rows { return stats }
        return (0, 0)
    }

    private static func deleteCount(_ client: PostgresClient, _ delete: PostgresQuery) async throws -> Int {
        var query = delete
        query.sql = "WITH deleted AS (\(query.sql) RETURNING 1) SELECT count(*) FROM deleted"
        for try await n in try await client.query(query).decode(Int.self) { return n }
        return 0
    }
}
