import Foundation
import PostgresNIO

/// The history facade for the app, CLI and MCP server: connects, keeps every transcript (Postgres, or the spool
/// while Postgres is down, replayed when it is back), prunes, fixes words and reports status.
///
/// `record` never waits more than 2 s on the database, so a stuck Postgres can't hold up the text going to the
/// cursor. Keep one instance around: after a failed insert it spools straight away and retries the database in
/// the background at most every 30 s.
public actor HistoryService: TranscriptRecorder {
    public struct Status: Codable, Sendable, Equatable {
        public var reachable: Bool
        /// Why it isn't reachable.
        public var error: String?
        /// The database URL without its password.
        public var database: String
        public var databaseBytes: Int64?
        public var rowCount: Int?
        public var oldest: Date?
        public var newest: Date?
        public var schemaVersion: Int?
        public var spoolLines: Int
    }

    public struct FixResult: Codable, Sendable {
        public var term: DictionaryTerm
        /// The latest transcript after re-correcting its raw text, when `applyToLast` found one.
        public var transcript: Transcript?
    }

    public nonisolated let enabled: Bool
    public nonisolated let db: Database
    public nonisolated let transcripts: TranscriptStore
    public nonisolated let dictionary: DictionaryStore
    public nonisolated let retention: Retention
    public nonisolated let spool: Spool
    /// False when built without a TranscriptStore: everything goes to the spool.
    private let useDatabase: Bool
    /// When an insert last failed; nil while the database is believed healthy.
    private var downSince: Date?
    private var reconnecting = false
    private var lastReconnect = Date.distantPast
    static let insertTimeout = 2.0
    static let reconnectInterval = 30.0

    public init(databaseURL: String = Config.History().databaseURL, enabled: Bool = true,
                spoolURL: URL = Paths.spoolFile, mirrorURL: URL = Paths.dictionaryMirror) {
        self.enabled = enabled
        db = Database(url: databaseURL)
        transcripts = TranscriptStore(db: db)
        dictionary = DictionaryStore(db: db, mirrorURL: mirrorURL)
        retention = Retention(db: db)
        spool = Spool(url: spoolURL)
        useDatabase = true
    }

    public init(config: Config) {
        self.init(databaseURL: config.history.databaseURL, enabled: config.history.enabled)
    }

    /// Wraps a store the caller connects itself (the app owns its Database). Without one, record only spools.
    public init(enabled: Bool, transcripts: TranscriptStore?, spool: Spool) {
        self.enabled = enabled
        db = transcripts?.db ?? Database(url: Config.History().databaseURL)
        self.transcripts = transcripts ?? TranscriptStore(db: db)
        dictionary = DictionaryStore(db: db)
        retention = Retention(db: db)
        self.spool = spool
        useDatabase = transcripts != nil
    }

    /// Connects (starting Homebrew Postgres once if it is down), runs migrations and drains the spool.
    /// Never throws; on `.unavailable` carry on and `record` spools.
    @discardableResult
    public func start(startServer: Bool = true) async -> Database.State {
        let state = await db.bootstrap(startServer: startServer)
        downSince = state == .ready ? nil : Date()
        if state == .ready { _ = try? await spool.drain(into: transcripts) }
        return state
    }

    /// Keeps a transcript before it is inserted at the cursor: Postgres if it answers within 2 s, else the spool.
    public func record(_ transcript: Transcript) async -> PersistOutcome {
        guard enabled else { return .disabled }
        if useDatabase, downSince == nil, await db.state == .ready {
            do {
                let store = transcripts
                _ = try await withTimeout(seconds: Self.insertTimeout) { try await store.insert(transcript) }
                if await spool.count() > 0 { Task { await self.drainSpool() } }
                return .stored
            } catch {
                downSince = Date()
            }
        }
        do {
            try await spool.append(transcript)
        } catch {
            return .failed
        }
        if useDatabase { scheduleReconnect() }
        return .spooled
    }

    /// Checks the database again (never starts the server) and drains the spool when it answers.
    @discardableResult
    public func reconnect() async -> Bool {
        lastReconnect = Date()
        let ok: Bool
        if await db.state == .ready {
            ok = await db.ping()
        } else {
            ok = await db.bootstrap(startServer: false) == .ready
        }
        downSince = ok ? nil : (downSince ?? Date())
        if ok { await drainSpool() }
        return ok
    }

    public func status() async -> Status {
        var status = Status(reachable: false, error: nil, database: db.location?.redacted ?? db.url,
                            databaseBytes: nil, rowCount: nil, oldest: nil, newest: nil, schemaVersion: nil,
                            spoolLines: await spool.count())
        do {
            let client = try await db.client()
            let rows = try await withTimeout(seconds: 5) {
                try await client.query("""
                    SELECT pg_database_size(current_database()), count(*), min(created_at), max(created_at),
                           (SELECT coalesce(max(version), 0)::int8 FROM schema_migrations)
                    FROM transcripts
                    """).collect()
            }
            for row in rows {
                let (bytes, count, oldest, newest, version) = try row.decode((Int64, Int, Date?, Date?, Int).self)
                status.reachable = true
                status.databaseBytes = bytes
                status.rowCount = count
                status.oldest = oldest
                status.newest = newest
                status.schemaVersion = version
            }
        } catch {
            status.error = Database.describe(error)
        }
        return status
    }

    @discardableResult
    public func prune(maxAgeDays: Int, maxBytes: Int64) async throws -> Retention.Result {
        try await retention.prune(maxAgeDays: maxAgeDays, maxBytes: maxBytes)
    }

    /// `fix` in the dictionary and, with `applyToLast`, re-run the corrector on the latest transcript's raw text
    /// and store the new final text (the raw text is kept). `phonetic` is the config's `dictionary.phonetic`, so
    /// the re-run matches what dictation would do now.
    public func fix(wrong: String, right: String, applyToLast: Bool = false, phonetic: Bool = true, source: String = "user")
        async throws -> FixResult {
        let term = try await dictionary.fix(wrong: wrong, right: right, source: source)
        guard applyToLast, var last = try await transcripts.latest().first else {
            return FixResult(term: term, transcript: nil)
        }
        let (text, corrections) = Corrector(terms: try await dictionary.list(), phonetic: phonetic).correct(last.rawText)
        try await transcripts.updateFinal(id: last.id, finalText: text, corrections: corrections)
        last.finalText = text
        last.corrections = corrections
        return FixResult(term: term, transcript: last)
    }

    public func close() async {
        await db.close()
    }

    private func drainSpool() async {
        _ = try? await spool.drain(into: transcripts)
    }

    private func scheduleReconnect() {
        guard !reconnecting, Date().timeIntervalSince(lastReconnect) > Self.reconnectInterval else { return }
        reconnecting = true
        Task {
            await self.reconnect()
            self.reconnectFinished()
        }
    }

    private func reconnectFinished() { reconnecting = false }
}
