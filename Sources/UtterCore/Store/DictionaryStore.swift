import Foundation
import PostgresNIO

/// Dictionary terms in Postgres, mirrored to `dictionary.json` after every change so the app keeps correcting
/// when the database is down and hot-reloads when an agent fixes a word.
public actor DictionaryStore {
    public let db: Database
    public let mirrorURL: URL

    public init(db: Database, mirrorURL: URL = Paths.dictionaryMirror) {
        self.db = db
        self.mirrorURL = mirrorURL
    }

    /// Every term, most recently used or fixed first (the order PromptBuilder wants).
    public func list() async throws -> [DictionaryTerm] {
        let client = try await db.client()
        return try await Self.decode(client.query("""
            SELECT \(unescaped: Self.columns) FROM dictionary_terms
            ORDER BY greatest(last_used_at, updated_at) DESC, canonical ASC
            """))
    }

    /// The term whose canonical spelling matches exactly, else case-insensitively, or whose id is `nameOrId`.
    public func find(_ nameOrId: String) async throws -> DictionaryTerm? {
        let client = try await db.client()
        return try await Self.find(nameOrId, on: client)
    }

    /// Updates the term with the same id, else inserts or replaces the one with the same canonical spelling.
    /// Aliases are trimmed and de-duplicated; a canonical starting with "/" is a command.
    @discardableResult
    public func upsert(_ term: DictionaryTerm) async throws -> DictionaryTerm {
        let client = try await db.client()
        let t = Self.normalized(term)
        guard !t.canonical.isEmpty else { throw StoreError.invalid("empty term") }
        let saved: DictionaryTerm = try await Self.mapUnique(t.canonical) {
            try await inTransaction(client) { connection in
                let byId = try await Self.decode(connection.query("""
                    UPDATE dictionary_terms SET canonical = \(t.canonical), heard_as = \(t.heardAs),
                      kind = \(t.kind.rawValue), enabled = \(t.enabled), source = \(t.source), updated_at = now()
                    WHERE id = \(t.id) RETURNING \(unescaped: Self.columns)
                    """, logger: Database.quietLogger))
                if let updated = byId.first { return updated }
                return try await Self.decode(connection.query("""
                    INSERT INTO dictionary_terms (id, canonical, heard_as, kind, enabled, source, created_at, updated_at)
                    VALUES (\(t.id), \(t.canonical), \(t.heardAs), \(t.kind.rawValue), \(t.enabled), \(t.source),
                            \(t.createdAt), now())
                    ON CONFLICT (canonical) DO UPDATE SET heard_as = EXCLUDED.heard_as, kind = EXCLUDED.kind,
                      enabled = EXCLUDED.enabled, source = EXCLUDED.source, updated_at = now()
                    RETURNING \(unescaped: Self.columns)
                    """, logger: Database.quietLogger))[0]
            }
        }
        try await writeMirror()
        return saved
    }

    /// Adds a heard-as spelling to an existing term (and takes it away from any other term, so it maps to one).
    @discardableResult
    public func addAlias(_ alias: String, to canonical: String) async throws -> DictionaryTerm {
        let client = try await db.client()
        let alias = Self.clean(alias)
        guard !alias.isEmpty else { throw StoreError.invalid("empty heard-as spelling") }
        let saved: DictionaryTerm = try await inTransaction(client) { connection in
            guard let term = try await Self.find(canonical, on: connection) else {
                throw StoreError.notFound("term \(canonical)")
            }
            return try await Self.attach(alias: alias, to: term, on: connection)
        }
        try await writeMirror()
        return saved
    }

    /// Deletes a term by canonical spelling (exact first, then case-insensitive) or id. Returns false when no
    /// term matched.
    @discardableResult
    public func remove(canonical: String) async throws -> Bool {
        let client = try await db.client()
        guard let term = try await Self.find(canonical, on: client) else { return false }
        try await client.query("DELETE FROM dictionary_terms WHERE id = \(term.id)")
        try await writeMirror()
        return true
    }

    /// "Dictation keeps writing `wrong`, I meant `right`": reuses the term `right` (matched case-insensitively) or
    /// creates it, adds `wrong` to its heard-as spellings, re-enables it, bumps updatedAt and rewrites the mirror.
    /// `wrong` is removed from every other term so it maps to exactly one word.
    @discardableResult
    public func fix(wrong: String, right: String, source: String = "user") async throws -> DictionaryTerm {
        let client = try await db.client()
        let wrong = Self.clean(wrong), right = Self.clean(right)
        guard !wrong.isEmpty, !right.isEmpty else { throw StoreError.invalid("fix needs both a wrong and a right word") }
        guard wrong != right else { throw StoreError.invalid("\"\(wrong)\" is already spelled that way") }
        let saved: DictionaryTerm = try await Self.mapUnique(right) {
            try await inTransaction(client) { connection in
                var term = try await Self.find(right, on: connection)
                if term == nil {
                    term = try await Self.decode(connection.query("""
                        INSERT INTO dictionary_terms (id, canonical, kind, source)
                        VALUES (\(UUID()), \(right), \(Self.inferKind(right).rawValue), \(source))
                        RETURNING \(unescaped: Self.columns)
                        """, logger: Database.quietLogger))[0]
                }
                return try await Self.attach(alias: wrong, to: term!, on: connection)
            }
        }
        try await writeMirror()
        return saved
    }

    /// Records that these terms were just used, so they lead the next prompt. Does not rewrite the mirror.
    public func touch(_ canonicals: [String]) async throws {
        guard !canonicals.isEmpty else { return }
        let client = try await db.client()
        try await client.query("UPDATE dictionary_terms SET last_used_at = now() WHERE canonical = ANY(\(canonicals))")
    }

    /// Rewrites `dictionary.json` from the database.
    public func writeMirror() async throws {
        try DictionaryMirror(url: mirrorURL).write(try await list())
    }

    // MARK: - Helpers

    static let columns = "id, canonical, heard_as, kind, enabled, source, created_at, updated_at"

    private static func attach(alias: String, to term: DictionaryTerm, on connection: PostgresConnection)
        async throws -> DictionaryTerm {
        let lowered = alias.lowercased()
        try await connection.query("""
            UPDATE dictionary_terms
            SET heard_as = array(SELECT a FROM unnest(heard_as) a WHERE lower(a) <> \(lowered)), updated_at = now()
            WHERE id <> \(term.id) AND \(lowered) = ANY(SELECT lower(a) FROM unnest(heard_as) a)
            """, logger: Database.quietLogger)
        var heardAs = term.heardAs
        if !heardAs.contains(where: { $0.lowercased() == lowered }) { heardAs.append(alias) }
        return try await decode(connection.query("""
            UPDATE dictionary_terms SET heard_as = \(heardAs), enabled = true, updated_at = now()
            WHERE id = \(term.id) RETURNING \(unescaped: columns)
            """, logger: Database.quietLogger))[0]
    }

    private static func find(_ nameOrId: String, on connection: PostgresConnection) async throws -> DictionaryTerm? {
        let name = clean(nameOrId)
        let id = UUID(uuidString: name)
        // Exact spelling wins over a case-insensitive match, so "Nova" and "nova" can coexist.
        return try await decode(connection.query("""
            SELECT \(unescaped: columns) FROM dictionary_terms
            WHERE id = \(id) OR canonical = \(name) OR lower(canonical) = lower(\(name))
            ORDER BY (id = \(id)) DESC NULLS LAST, (canonical = \(name)) DESC, canonical ASC LIMIT 1
            """, logger: Database.quietLogger)).first
    }

    private static func find(_ nameOrId: String, on client: PostgresClient) async throws -> DictionaryTerm? {
        try await client.withConnection { try await find(nameOrId, on: $0) }
    }

    /// Turns a unique violation on canonical into a readable error.
    private static func mapUnique<T: Sendable>(_ canonical: String, isolation: isolated (any Actor)? = #isolation,
                                               _ body: () async throws -> sending T) async throws -> sending T {
        do {
            return try await body()
        } catch let error as PSQLError where error.serverInfo?[.sqlState] == "23505" {
            throw StoreError.invalid("a term spelled \"\(canonical)\" already exists")
        }
    }

    static func normalized(_ term: DictionaryTerm) -> DictionaryTerm {
        var t = term
        t.canonical = clean(t.canonical)
        var seen = Set<String>()
        t.heardAs = t.heardAs.map(clean).filter { alias in
            !alias.isEmpty && alias != t.canonical && seen.insert(alias.lowercased()).inserted
        }
        if t.canonical.hasPrefix("/") { t.kind = .command }
        return t
    }

    static func inferKind(_ canonical: String) -> DictionaryTerm.Kind {
        canonical.hasPrefix("/") ? .command : .word
    }

    /// Trims and collapses inner whitespace, so "exo   what" and "exo what" are one alias.
    static func clean(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func decode(_ rows: PostgresRowSequence) async throws -> [DictionaryTerm] {
        var out: [DictionaryTerm] = []
        for try await (id, canonical, heardAs, kind, enabled, source, createdAt, updatedAt)
            in rows.decode((UUID, String, [String], String, Bool, String, Date, Date).self) {
            out.append(DictionaryTerm(
                id: id, canonical: canonical, heardAs: heardAs, kind: DictionaryTerm.Kind(rawValue: kind) ?? .word,
                enabled: enabled, source: source, createdAt: createdAt, updatedAt: updatedAt))
        }
        return out
    }
}
