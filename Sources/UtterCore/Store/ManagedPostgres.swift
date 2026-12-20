import Foundation

/// Utter's own PostgreSQL server, used when `history.databaseURL` is empty (the default).
///
/// It is a private cluster in `~/Library/Application Support/Utter/Postgres`, run with the
/// Homebrew `postgresql@18` binaries (the cask depends on them). It listens on a Unix socket in
/// that directory only (no TCP port, so it never collides with another Postgres on 5432), trusts
/// only this user (socket mode 0700), and is created on first use. The app starts it at launch
/// and stops it when it quits; the CLI starts it when it needs the history and the app is not
/// running.
public enum ManagedPostgres {
    public static let port = 5432

    public static var root: URL { Paths.appSupport.appendingPathComponent("Postgres", isDirectory: true) }
    public static var dataDir: URL { root.appendingPathComponent("data", isDirectory: true) }
    public static var logFile: URL { root.appendingPathComponent("server.log") }
    /// The directory holding the socket; libpq tools take it as `-h`.
    public static var socketDirectory: String { root.path }
    public static var socketPath: String { socketDirectory + "/.s.PGSQL.\(port)" }

    /// The server's bin directory: the version the data was made with, else the newest Homebrew
    /// postgresql@N (18 first). `UTTER_PG_BIN` overrides.
    public static func binDirectory() -> String? {
        let fm = FileManager.default
        if let dir = ProcessInfo.processInfo.environment["UTTER_PG_BIN"], !dir.isEmpty {
            return fm.isExecutableFile(atPath: dir + "/pg_ctl") ? dir : nil
        }
        let made = (try? String(contentsOf: dataDir.appendingPathComponent("PG_VERSION"), encoding: .utf8))
            .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let versions = made.map { [$0] } ?? [18, 17, 16, 15, 14]
        for v in versions {
            for prefix in ["/opt/homebrew", "/usr/local"] {
                let dir = "\(prefix)/opt/postgresql@\(v)/bin"
                if fm.isExecutableFile(atPath: dir + "/pg_ctl") { return dir }
            }
        }
        return nil
    }

    public static var isInitialized: Bool {
        FileManager.default.fileExists(atPath: dataDir.appendingPathComponent("PG_VERSION").path)
    }

    public static var isRunning: Bool {
        FileManager.default.fileExists(atPath: dataDir.appendingPathComponent("postmaster.pid").path)
    }

    /// Creates the cluster if needed and starts the server; returns once it accepts connections
    /// (pg_ctl -w). Starting one that is already running (the app and the CLI racing) is fine.
    public static func start() async throws {
        guard socketPath.utf8.count < 104 else {
            throw UtterError.databaseUnavailable("the socket path \(socketPath) is too long for macOS; set history.databaseURL to a server")
        }
        guard let bin = binDirectory() else {
            throw UtterError.databaseUnavailable("PostgreSQL is not installed: brew install postgresql@18")
        }
        try Paths.ensureDirectory(root)
        if !isInitialized { try await initialize(bin: bin) }
        // A Finder/`open` launch has no LANG; postmaster then dies with "became multithreaded during startup".
        let r = try await Database.run(bin + "/pg_ctl", ["-D", dataDir.path, "-l", logFile.path, "-w", "-t", "30", "start"],
                                       environment: ["LC_ALL": "C"], timeout: 45)
        if r.status != 0 {
            // A server another process just started is as good as ours.
            let probe = try await Database.run(bin + "/pg_ctl", ["-D", dataDir.path, "status"], timeout: 10)
            guard probe.status == 0 else {
                let why = (r.err + r.out).trimmingCharacters(in: .whitespacesAndNewlines)
                throw UtterError.databaseUnavailable("could not start Utter's Postgres (\(why)); see \(logFile.path)")
            }
        }
    }

    /// Stops the server if it runs (fast shutdown: open sessions are closed, nothing is lost).
    public static func stop() {
        guard isRunning, let bin = binDirectory() else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: bin + "/pg_ctl")
        process.arguments = ["-D", dataDir.path, "-m", "fast", "-w", "-t", "10", "stop"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return }
        process.waitUntilExit()
    }

    private static func initialize(bin: String) async throws {
        // initdb wants a missing or empty directory; a half-made one from a failed run is not ours to keep.
        if FileManager.default.fileExists(atPath: dataDir.path) { try FileManager.default.removeItem(at: dataDir) }
        let r = try await Database.run(bin + "/initdb", [
            "-D", dataDir.path, "-U", NSUserName(), "-A", "trust", "-E", "UTF8", "--locale=C", "--no-instructions",
        ], environment: ["LC_ALL": "C"], timeout: 120)
        guard r.status == 0 else {
            let why = (r.err + r.out).trimmingCharacters(in: .whitespacesAndNewlines)
            throw UtterError.databaseUnavailable("initdb failed: \(why)")
        }
        let quoted = socketDirectory.replacingOccurrences(of: "'", with: "''")
        let settings = """

            # Utter: a private server for this user, on a Unix socket only.
            listen_addresses = ''
            port = \(port)
            unix_socket_directories = '\(quoted)'
            unix_socket_permissions = 0700
            max_connections = 20
            shared_buffers = 32MB

            """
        let conf = dataDir.appendingPathComponent("postgresql.conf")
        let handle = try FileHandle(forWritingTo: conf)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(settings.utf8))
    }
}
