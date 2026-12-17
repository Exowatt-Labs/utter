import Foundation

/// `pg_dump -Fc` of the `utter` database. Scaffold stub, owned by the store worker.
public enum Backup {
    /// Writes the dump to `path` (default: a dated file in the current directory) and returns it.
    public static func run(databaseURL: String, to path: URL?) async throws -> URL {
        throw UtterError.notImplemented("Backup.run")
    }
}
