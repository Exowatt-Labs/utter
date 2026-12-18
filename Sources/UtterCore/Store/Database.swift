import Foundation
import PostgresNIO

/// Where the history database lives, parsed from `history.databaseURL`
/// (`postgres://[user[:password]@]host[:port]/database[?sslmode=require]`). The user defaults to the login user,
/// like libpq, so the stock `postgres://localhost:5432/utter` works with Homebrew's local trust auth.
public struct DatabaseLocation: Sendable, Equatable {
    public var host: String
    public var port: Int
    public var user: String
    public var password: String?
    public var database: String
    public var requireTLS: Bool
    /// Utter's own server (`history.databaseURL` empty): `host` is its socket directory.
    public var isManaged = false

    public init(url: String) throws {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "managed" {
            host = ManagedPostgres.socketDirectory
            port = ManagedPostgres.port
            user = NSUserName()
            password = nil
            database = "utter"
            requireTLS = false
            isManaged = true
            return
        }
        guard let parts = URLComponents(string: url), let scheme = parts.scheme,
              scheme == "postgres" || scheme == "postgresql" else {
            throw UtterError.invalidConfig("history.databaseURL must look like postgres://localhost:5432/utter")
        }
        host = parts.host.flatMap { $0.isEmpty ? nil : $0 } ?? "localhost"
        port = parts.port ?? 5432
        user = parts.user.flatMap { $0.isEmpty ? nil : $0 } ?? NSUserName()
        password = parts.password
        let path = parts.path.hasPrefix("/") ? String(parts.path.dropFirst()) : parts.path
        database = path.isEmpty ? "utter" : path
        let sslmode = parts.queryItems?.first(where: { $0.name == "sslmode" })?.value ?? "disable"
        requireTLS = ["require", "verify-ca", "verify-full"].contains(sslmode)
    }

    /// Only a server on this Mac may be started with `brew services`.
    public var isLocal: Bool { isManaged || ["localhost", "127.0.0.1", "::1"].contains(host) }

    /// The URL without the password, safe to show in status output.
    public var redacted: String {
        isManaged ? "Utter's Postgres (\(host))" : "postgres://\(user)@\(host):\(port)/\(database)"
    }

    func connectionConfiguration(database: String) throws -> PostgresConnection.Configuration {
        if isManaged {
            var config = PostgresConnection.Configuration(unixSocketPath: ManagedPostgres.socketPath, username: user,
                                                          password: nil, database: database)
            config.options.connectTimeout = .seconds(3)
            return config
        }
        let tls: PostgresConnection.Configuration.TLS =
            requireTLS ? .require(try NIOSSLContext(configuration: .makeClientConfiguration())) : .disable
        var config = PostgresConnection.Configuration(
            host: host, port: port, username: user, password: password, database: database, tls: tls)
        config.options.connectTimeout = .seconds(3)
        return config
    }

    func clientConfiguration() -> PostgresClient.Configuration {
        if isManaged {
            var config = PostgresClient.Configuration(unixSocketPath: ManagedPostgres.socketPath, username: user,
                                                      password: nil, database: database)
            config.options.connectTimeout = .seconds(3)
            config.options.maximumConnections = 4
            return config
        }
        var config = PostgresClient.Configuration(
            host: host, port: port, username: user, password: password, database: database,
            tls: requireTLS ? .require(.makeClientConfiguration()) : .disable)
        config.options.connectTimeout = .seconds(3)
        config.options.maximumConnections = 4
        return config
    }
}

/// Owns the connection pool to the `utter` database. `bootstrap()` never throws: when Postgres can't be reached it
/// returns `.unavailable` and callers spool transcripts until it comes back.
public actor Database {
    public enum State: Sendable, Equatable {
        case ready
        /// Postgres is unreachable even after one start attempt; callers spool.
        case unavailable(String)
    }

    public nonisolated let url: String
    /// nil when `url` doesn't parse; `bootstrap()` then reports why.
    public nonisolated let location: DatabaseLocation?
    private let urlError: String?
    public private(set) var state: State = .unavailable("not connected yet")
    private var pool: PostgresClient?
    private var runTask: Task<Void, Never>?
    private var connecting: Task<State, Never>?
    private var triedBrewStart = false

    static let quietLogger: Logger = {
        var logger = Logger(label: "utter.store")
        logger.logLevel = .critical
        return logger
    }()

    public init(url: String) {
        self.url = url
        do {
            location = try DatabaseLocation(url: url)
            urlError = nil
        } catch {
            location = nil
            urlError = error.localizedDescription
        }
    }

    /// Connects, creates the database if missing and runs migrations. If the server is down it tries
    /// `brew services start postgresql@18` once per process (local servers only) and waits up to 10 s.
    /// Concurrent callers share one attempt.
    @discardableResult
    public func bootstrap(startServer: Bool = true) async -> State {
        if state == .ready { return .ready }
        if let connecting { return await connecting.value }
        let attempt = Task { await self.connect(startServer: startServer) }
        connecting = attempt
        let result = await attempt.value
        connecting = nil
        return result
    }

    /// The pool, or `UtterError.databaseUnavailable` before a successful `bootstrap()`.
    public func client() throws -> PostgresClient {
        guard let pool, state == .ready else {
            if case .unavailable(let why) = state { throw UtterError.databaseUnavailable(why) }
            throw UtterError.databaseUnavailable("not connected")
        }
        return pool
    }

    /// A cheap liveness check through the pool.
    public func ping(timeout: Double = 2) async -> Bool {
        guard let pool, state == .ready else { return false }
        do {
            try await withTimeout(seconds: timeout) { _ = try await pool.query("SELECT 1").collect() }
            return true
        } catch {
            return false
        }
    }

    /// Applies pending migrations (bootstrap already does) and returns the versions it ran.
    @discardableResult
    public func migrate() async throws -> [Int] {
        try await Migrations.run(on: client())
    }

    public func schemaVersion() async throws -> Int {
        try await Migrations.currentVersion(on: client())
    }

    public func close() async {
        runTask?.cancel()
        await runTask?.value
        runTask = nil
        pool = nil
        state = .unavailable("closed")
    }

    // MARK: - Bootstrap steps

    private func connect(startServer: Bool) async -> State {
        guard let location else {
            state = .unavailable(urlError ?? "bad database URL")
            return state
        }
        do {
            try await ensureDatabase(location, startServer: startServer)
            let client = PostgresClient(configuration: location.clientConfiguration())
            let task = Task { await client.run() }
            do {
                try await withTimeout(seconds: 15) { _ = try await Migrations.run(on: client) }
            } catch {
                task.cancel()
                throw error
            }
            pool = client
            runTask = task
            state = .ready
        } catch {
            state = .unavailable(Self.describe(error))
        }
        return state
    }

    private func ensureDatabase(_ location: DatabaseLocation, startServer: Bool) async throws {
        do {
            try await Self.probe(location, database: location.database)
        } catch let error as PSQLError where error.serverInfo?[.sqlState] == "3D000" {
            // invalid_catalog_name: the server is up, the database doesn't exist yet.
            try await Self.createDatabase(location)
        } catch let error as PSQLError where error.serverInfo != nil {
            throw error // the server answered (auth, permissions): starting it won't help
        } catch {
            if location.isManaged {
                guard startServer, !triedBrewStart else { throw error }
                triedBrewStart = true
                try await ManagedPostgres.start()
                try await Self.waitForServer(location, seconds: 10)
                return try await ensureDatabase(location, startServer: false)
            }
            guard startServer, location.isLocal, !triedBrewStart, let brew = Self.brewWithPostgres() else { throw error }
            triedBrewStart = true
            _ = try? await Self.run(brew, ["services", "start", "postgresql@18"], timeout: 30)
            try await Self.waitForServer(location, seconds: 10)
            try await ensureDatabase(location, startServer: false)
        }
    }

    private static func waitForServer(_ location: DatabaseLocation, seconds: Double) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            do {
                return try await probe(location, database: "postgres")
            } catch let error as PSQLError where error.serverInfo != nil {
                return // it answers, even if with an error; the next step reports that error
            } catch {
                if Date() > deadline { throw error }
                try await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private static func probe(_ location: DatabaseLocation, database: String) async throws {
        let connection = try await PostgresConnection.connect(
            configuration: location.connectionConfiguration(database: database), id: 1, logger: quietLogger)
        defer { Task { try? await connection.close() } }
        _ = try await connection.query("SELECT 1", logger: quietLogger).collect()
    }

    private static func createDatabase(_ location: DatabaseLocation) async throws {
        let connection = try await PostgresConnection.connect(
            configuration: location.connectionConfiguration(database: "postgres"), id: 2, logger: quietLogger)
        defer { Task { try? await connection.close() } }
        let name = location.database
        let exists = try await connection.query(
            "SELECT 1 FROM pg_database WHERE datname = \(name)", logger: quietLogger).collect()
        guard exists.isEmpty else { return }
        let quoted = "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        do {
            try await connection.query(PostgresQuery(unsafeSQL: "CREATE DATABASE \(quoted)"), logger: quietLogger)
        } catch let error as PSQLError where error.serverInfo?[.sqlState] == "42P04" {
            // duplicate_database: the app and the CLI raced to create it; it exists either way.
        }
    }

    /// Homebrew's `brew`, but only when the postgresql@18 formula is installed.
    static func brewWithPostgres() -> String? {
        for prefix in ["/opt/homebrew", "/usr/local"] {
            let brew = prefix + "/bin/brew"
            if FileManager.default.isExecutableFile(atPath: brew),
               FileManager.default.fileExists(atPath: prefix + "/opt/postgresql@18") {
                return brew
            }
        }
        return nil
    }

    /// Runs a command and returns its exit status and output; terminates it after `timeout` seconds.
    static func run(_ path: String, _ arguments: [String], environment: [String: String] = [:],
                    timeout: Double) async throws -> (status: Int32, out: String, err: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let killer = Task {
            try? await Task.sleep(for: .milliseconds(Int(timeout * 1000)))
            if !Task.isCancelled, process.isRunning { process.terminate() }
        }
        // Drain both pipes before waiting so a chatty child can't fill one and block forever.
        async let outData = Task.detached { out.fileHandleForReading.readDataToEndOfFile() }.value
        async let errData = Task.detached { err.fileHandleForReading.readDataToEndOfFile() }.value
        let (o, e) = await (outData, errData)
        process.waitUntilExit()
        killer.cancel()
        return (process.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? PSQLError {
            if let message = error.serverInfo?[.message] { return message }
            if let underlying = error.underlying { return "\(underlying)" }
            return "\(error.code)"
        }
        if let error = error as? PostgresTransactionError,
           let inner = error.closureError ?? error.commitError ?? error.beginError {
            return describe(inner)
        }
        if let error = error as? LocalizedError, let text = error.errorDescription { return text }
        return "\(error)"
    }
}

/// Runs `body` in a transaction and rethrows the body's own error rather than the transaction wrapper, so callers
/// can match on `StoreError`.
func inTransaction<T: Sendable>(
    _ client: PostgresClient, isolation: isolated (any Actor)? = #isolation,
    _ body: (PostgresConnection) async throws -> sending T
) async throws -> sending T {
    do {
        return try await client.withTransaction(logger: Database.quietLogger, isolation: isolation, body)
    } catch let error as PostgresTransactionError {
        throw error.closureError ?? error.commitError ?? error.beginError ?? error
    }
}
