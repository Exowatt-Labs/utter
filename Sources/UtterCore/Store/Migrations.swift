import Foundation
import PostgresNIO

/// Numbered schema migrations, applied in one transaction under an advisory lock so the app and the CLI can both
/// run them at startup without racing. Never edit a shipped migration; append a new version.
enum Migrations {
    static let all: [(version: Int, statements: [String])] = [
        (1, [
            """
            CREATE TABLE transcripts (
              id uuid PRIMARY KEY,
              created_at timestamptz NOT NULL DEFAULT now(),
              raw_text text,
              final_text text,
              corrections jsonb,
              engine text,
              model text,
              audio_ms int,
              latency_ms int,
              app_bundle_id text,
              app_name text,
              chars int
            )
            """,
            "CREATE INDEX transcripts_created_at_idx ON transcripts (created_at DESC)",
            "CREATE INDEX transcripts_final_text_fts_idx ON transcripts USING gin (to_tsvector('english', final_text))",
            """
            CREATE TABLE dictionary_terms (
              id uuid PRIMARY KEY,
              canonical text NOT NULL UNIQUE,
              heard_as text[] NOT NULL DEFAULT '{}',
              kind text NOT NULL DEFAULT 'word',
              enabled bool NOT NULL DEFAULT true,
              source text NOT NULL DEFAULT 'user',
              created_at timestamptz NOT NULL DEFAULT now(),
              updated_at timestamptz NOT NULL DEFAULT now(),
              last_used_at timestamptz
            )
            """,
        ]),
    ]

    static var latestVersion: Int { all.map(\.version).max() ?? 0 }

    /// Applies the missing migrations and returns the versions it applied (empty when already current).
    @discardableResult
    static func run(on client: PostgresClient) async throws -> [Int] {
        try await inTransaction(client) { connection in
            let logger = Database.quietLogger
            // Any constant works as the key; it only has to be the same for every Utter process.
            try await connection.query("SELECT pg_advisory_xact_lock(7420114051)", logger: logger)
            try await connection.query(
                "CREATE TABLE IF NOT EXISTS schema_migrations (version int PRIMARY KEY)", logger: logger)
            var applied = Set<Int>()
            for try await version in try await connection.query(
                "SELECT version FROM schema_migrations", logger: logger).decode(Int.self) {
                applied.insert(version)
            }
            var ran: [Int] = []
            for migration in all where !applied.contains(migration.version) {
                for statement in migration.statements {
                    try await connection.query(PostgresQuery(unsafeSQL: statement), logger: logger)
                }
                try await connection.query(
                    "INSERT INTO schema_migrations (version) VALUES (\(migration.version))", logger: logger)
                ran.append(migration.version)
            }
            return ran
        }
    }

    /// The highest applied version, or 0 for an empty database.
    static func currentVersion(on client: PostgresClient) async throws -> Int {
        let rows = try await client.query(
            "SELECT coalesce(max(version), 0)::int8 FROM schema_migrations").decode(Int.self)
        for try await version in rows { return version }
        return 0
    }
}
