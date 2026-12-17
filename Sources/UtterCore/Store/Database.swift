import Foundation
import PostgresNIO

/// The local Postgres connection (database `utter`). Scaffold stub, owned by the store worker.
public actor Database {
    public enum State: Sendable, Equatable {
        case ready
        /// Postgres is unreachable even after one `brew services start postgresql@18`; callers spool.
        case unavailable(String)
    }

    public let url: String

    public init(url: String) {
        self.url = url
    }

    /// Creates the `utter` database if needed and runs migrations.
    public func bootstrap() async -> State {
        .unavailable("Database.bootstrap is not implemented yet")
    }

    public func close() async {}
}
