import Foundation

/// `pg_dump -Fc` of the `utter` database (restore with `restoreCommand`).
public enum Backup {
    /// Homebrew's postgresql@18 pg_dump first (it matches the server Utter uses), then PATH.
    public static func pgDumpPath() -> String? {
        var candidates = ManagedPostgres.binDirectory().map { [$0 + "/pg_dump"] } ?? []
        candidates += ["/opt/homebrew/opt/postgresql@18/bin/pg_dump", "/usr/local/opt/postgresql@18/bin/pg_dump"]
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        candidates += path.split(separator: ":").map { "\($0)/pg_dump" }
        candidates += ["/opt/homebrew/bin/pg_dump", "/usr/local/bin/pg_dump"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The command that restores `dump` into the database: the `pg_restore` next to the `pg_dump` that wrote it
    /// (an older one on PATH can't read a newer dump).
    public static func restoreCommand(databaseURL: String, dump: URL) -> String {
        let tool = pgDumpPath().map { ($0 as NSString).deletingLastPathComponent + "/pg_restore" } ?? "pg_restore"
        let location = try? DatabaseLocation(url: databaseURL)
        let database = location?.database ?? "utter"
        let quote = { (s: String) in s.contains(where: { " '\"$\\".contains($0) }) ? "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" : s }
        let host = location.map { $0.isManaged ? " -h \(quote($0.host))" : "" } ?? ""
        return "\(quote(tool)) --clean --if-exists\(host) -d \(quote(database)) \(quote(dump.path))"
    }

    /// Writes the dump to `path` (default: `utter-<ET timestamp>.dump` in the current directory) and returns it.
    public static func run(databaseURL: String, to path: URL?) async throws -> URL {
        let location = try DatabaseLocation(url: databaseURL)
        guard let pgDump = pgDumpPath() else {
            throw UtterError.databaseUnavailable("pg_dump not found (brew install postgresql@18)")
        }
        let stamp = Eastern.formatter("yyyyMMdd-HHmmss").string(from: Date())
        let target = path ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("utter-\(stamp).dump")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        // The password goes through the environment so it never shows in `ps`.
        var environment: [String: String] = [:]
        if let password = location.password { environment["PGPASSWORD"] = password }
        if location.requireTLS { environment["PGSSLMODE"] = "require" }
        let result = try await Database.run(pgDump, [
            "-Fc", "-f", target.path, "-h", location.host, "-p", String(location.port), "-U", location.user,
            "-d", location.database,
        ], environment: environment, timeout: 3600)
        guard result.status == 0 else {
            let why = result.err.trimmingCharacters(in: .whitespacesAndNewlines)
            throw UtterError.io("pg_dump failed (exit \(result.status)): \(why)")
        }
        chmod(target.path, 0o600) // history is private
        return target
    }
}
