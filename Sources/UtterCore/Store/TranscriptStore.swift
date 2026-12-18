import Foundation
import PostgresNIO

/// The voice clipboard: every transcript, searchable, in the `transcripts` table.
public actor TranscriptStore {
    public enum ExportFormat: String, Codable, Sendable, CaseIterable {
        case jsonl, md
    }

    public struct Page: Codable, Sendable {
        public var items: [Transcript]
        /// Pass back as `cursor` to get the next page; nil when there is none.
        public var nextCursor: String?

        public init(items: [Transcript], nextCursor: String?) {
            self.items = items
            self.nextCursor = nextCursor
        }
    }

    public let db: Database

    public init(db: Database) {
        self.db = db
    }

    /// Inserts a transcript. Returns false when its id is already stored, which makes spool replays and retries
    /// harmless.
    @discardableResult
    public func insert(_ transcript: Transcript) async throws -> Bool {
        let t = transcript
        let corrections = try Self.encodeCorrections(t.corrections)
        let rows = try await db.client().query("""
            INSERT INTO transcripts (id, created_at, raw_text, final_text, corrections, engine, model, audio_ms,
                                     latency_ms, app_bundle_id, app_name, chars)
            VALUES (\(t.id), \(t.createdAt), \(t.rawText), \(t.finalText), \(corrections)::jsonb, \(t.engine),
                    \(t.model), \(t.audioMs), \(t.latencyMs), \(t.appBundleId), \(t.appName), \(t.finalText.count))
            ON CONFLICT (id) DO NOTHING
            RETURNING id
            """).collect()
        return !rows.isEmpty
    }

    public func get(id: UUID) async throws -> Transcript? {
        let rows = try await db.client().query(
            "SELECT \(unescaped: Self.columns) FROM transcripts WHERE id = \(id)")
        return try await Self.decode(rows).first?.transcript
    }

    /// Newest first.
    public func latest(limit: Int = 1) async throws -> [Transcript] {
        try await search(query: nil, since: nil, until: nil, app: nil, limit: limit, cursor: nil).items
    }

    /// Newest first; every row when `query` is nil or empty. `query` matches Postgres full-text search (English
    /// stemming, so "running" also finds "run") or, as a fallback for partial words, slash commands and stop
    /// words, a case-insensitive substring of the final text. `app` matches the bundle id exactly or the app name
    /// case-insensitively. `since` is inclusive, `until` exclusive.
    public func search(query: String? = nil, since: Date? = nil, until: Date? = nil, app: String? = nil,
                       limit: Int = 50, cursor: String? = nil) async throws -> Page {
        let text = query.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let pattern = text.map { "%" + Self.escapeLike($0) + "%" }
        let app = app.flatMap { $0.isEmpty ? nil : $0 }
        let limit = max(1, min(limit, 1000))
        var afterMicros: Int64?
        var afterId: UUID?
        if let cursor {
            // The cursor is "<created_at in µs since 1970>_<id>" of the last row on the previous page.
            let parts = cursor.split(separator: "_", maxSplits: 1)
            guard parts.count == 2, let micros = Int64(parts[0]), let id = UUID(uuidString: String(parts[1])) else {
                throw StoreError.invalid("bad cursor \(cursor)")
            }
            afterMicros = micros
            afterId = id
        }
        let rows = try await db.client().query("""
            SELECT \(unescaped: Self.columns) FROM transcripts
            WHERE (\(text)::text IS NULL
                   OR to_tsvector('english', final_text) @@ websearch_to_tsquery('english', \(text)::text)
                   OR final_text ILIKE \(pattern)::text)
              AND (\(since)::timestamptz IS NULL OR created_at >= \(since)::timestamptz)
              AND (\(until)::timestamptz IS NULL OR created_at < \(until)::timestamptz)
              AND (\(app)::text IS NULL OR app_bundle_id = \(app)::text OR lower(app_name) = lower(\(app)::text))
              AND (\(afterMicros)::int8 IS NULL
                   OR (created_at, id) < (timestamptz 'epoch' + \(afterMicros)::int8 * interval '1 microsecond',
                                          \(afterId)::uuid))
            ORDER BY created_at DESC, id DESC
            LIMIT \(limit + 1)
            """)
        var decoded = try await Self.decode(rows)
        var next: String?
        if decoded.count > limit {
            decoded.removeLast(decoded.count - limit)
            if let last = decoded.last { next = "\(last.micros)_\(last.transcript.id.uuidString)" }
        }
        return Page(items: decoded.map(\.transcript), nextCursor: next)
    }

    /// Replaces final text and corrections (after a dictionary fix). Raw text never changes.
    @discardableResult
    public func updateFinal(id: UUID, finalText: String, corrections: [Correction]) async throws -> Bool {
        let encoded = try Self.encodeCorrections(corrections)
        return try await !db.client().query("""
            UPDATE transcripts SET final_text = \(finalText), corrections = \(encoded)::jsonb, chars = \(finalText.count)
            WHERE id = \(id) RETURNING id
            """).collect().isEmpty
    }

    /// Returns false when no row had that id.
    @discardableResult
    public func delete(id: UUID) async throws -> Bool {
        try await !db.client().query("DELETE FROM transcripts WHERE id = \(id) RETURNING id").collect().isEmpty
    }

    /// Oldest first. `jsonl` is one Transcript per line (UtterJSON, dates with the US Eastern offset); `md` is
    /// grouped by day in US Eastern.
    public func export(format: ExportFormat, since: Date? = nil, until: Date? = nil) async throws -> String {
        let rows = try await db.client().query("""
            SELECT \(unescaped: Self.columns) FROM transcripts
            WHERE (\(since)::timestamptz IS NULL OR created_at >= \(since)::timestamptz)
              AND (\(until)::timestamptz IS NULL OR created_at < \(until)::timestamptz)
            ORDER BY created_at ASC, id ASC
            """)
        let transcripts = try await Self.decode(rows).map(\.transcript)
        switch format {
        case .jsonl: return try Self.jsonl(transcripts)
        case .md: return Self.markdown(transcripts)
        }
    }

    // MARK: - Formatting

    static func jsonl(_ transcripts: [Transcript]) throws -> String {
        let encoder = UtterJSON.encoder(timeZone: Eastern.timeZone)
        return try transcripts.map { String(decoding: try encoder.encode($0), as: UTF8.self) + "\n" }.joined()
    }

    static func markdown(_ transcripts: [Transcript]) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Eastern.timeZone
        let day = Eastern.formatter("EEEE, MMMM d, yyyy")
        let time = Eastern.formatter("h:mm a")
        var out = "# Utter history\n"
        var currentDay: DateComponents?
        for t in transcripts {
            let components = calendar.dateComponents([.year, .month, .day], from: t.createdAt)
            if components != currentDay {
                currentDay = components
                out += "\n## \(day.string(from: t.createdAt)) (ET)\n\n"
            }
            var label = time.string(from: t.createdAt)
            if let app = t.appName ?? t.appBundleId { label += " · \(app)" }
            // Indent continuation lines so multi-line dictation stays inside its list item.
            let body = t.finalText.replacingOccurrences(of: "\n", with: "\n  ")
            out += "- **\(label)**: \(body)\n"
        }
        return out
    }

    // MARK: - Rows

    static let columns = """
        id, created_at, raw_text, final_text, corrections::text, engine, model, audio_ms, latency_ms,
        app_bundle_id, app_name, (extract(epoch FROM created_at) * 1000000)::int8
        """

    static func decode(_ rows: PostgresRowSequence) async throws -> [(transcript: Transcript, micros: Int64)] {
        var out: [(transcript: Transcript, micros: Int64)] = []
        let decoder = JSONDecoder()
        for try await (id, createdAt, raw, final, corrections, engine, model, audioMs, latencyMs, bundle, appName, micros)
            in rows.decode((UUID, Date, String?, String?, String?, String?, String?, Int?, Int?, String?, String?, Int64).self) {
            let parsed = try corrections.map { try decoder.decode([Correction].self, from: Data($0.utf8)) } ?? []
            out.append((Transcript(
                id: id, createdAt: createdAt, rawText: raw ?? "", finalText: final ?? "", corrections: parsed,
                engine: engine ?? "", model: model ?? "", audioMs: audioMs ?? 0, latencyMs: latencyMs ?? 0,
                appBundleId: bundle, appName: appName), micros))
        }
        return out
    }

    static func encodeCorrections(_ corrections: [Correction]) throws -> String {
        String(decoding: try JSONEncoder().encode(corrections), as: UTF8.self)
    }

    static func escapeLike(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }
}
