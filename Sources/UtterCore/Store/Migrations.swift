import Foundation

/// Ordered schema migrations (see SPEC "Postgres schema"). Scaffold stub, owned by the store worker.
enum Migrations {
    static let all: [(version: Int, sql: String)] = []
}
