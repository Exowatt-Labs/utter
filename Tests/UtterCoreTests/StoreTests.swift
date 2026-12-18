import Foundation
import PostgresNIO
import Testing
@testable import UtterCore

/// Store tests run against a throwaway database on the local Postgres (`utter_test_store`, created and dropped
/// here). They skip when `UTTER_SKIP_DB_TESTS=1` or nothing answers on localhost:5432.
enum StoreTestDB {
    static let name = "utter_test_store"
    static let url = "postgres://localhost:5432/\(name)"

    static func available() async -> Bool {
        if ProcessInfo.processInfo.environment["UTTER_SKIP_DB_TESTS"] == "1" { return false }
        guard let location = try? DatabaseLocation(url: "postgres://localhost:5432/postgres"),
              let config = try? location.connectionConfiguration(database: "postgres") else { return false }
        do {
            let connection = try await PostgresConnection.connect(configuration: config, id: 9, logger: Database.quietLogger)
            try? await connection.close()
            return true
        } catch {
            return false
        }
    }

    static func drop() async throws {
        let location = try DatabaseLocation(url: url)
        let connection = try await PostgresConnection.connect(
            configuration: location.connectionConfiguration(database: "postgres"), id: 10, logger: Database.quietLogger)
        defer { Task { try? await connection.close() } }
        try await connection.query(PostgresQuery(unsafeSQL: "DROP DATABASE IF EXISTS \(name) WITH (FORCE)"),
                                   logger: Database.quietLogger)
    }

    /// A fresh, migrated database for one test; dropped afterwards even when the test fails.
    static func with(_ body: (Database) async throws -> Void) async throws {
        try await drop()
        let db = Database(url: url)
        do {
            let state = await db.bootstrap(startServer: false)
            #expect(state == .ready)
            try await body(db)
        } catch {
            await db.close()
            try await drop()
            throw error
        }
        await db.close()
        try await drop()
    }

    static func scratchDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("utter-store-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

func transcript(_ text: String, minutesAgo: Double = 0, app: String? = nil, raw: String? = nil) -> Transcript {
    Transcript(createdAt: Date().addingTimeInterval(-minutesAgo * 60), rawText: raw ?? text, finalText: text,
               engine: "whisper", model: "large-v3-turbo", audioMs: 1000, latencyMs: 200,
               appBundleId: app.map { "com.example.\($0.lowercased())" }, appName: app)
}

@Suite("Store (Postgres)", .serialized, .enabled("needs a local Postgres on :5432") { await StoreTestDB.available() })
struct StorePostgresTests {
    @Test func migrationsAreIdempotent() async throws {
        try await StoreTestDB.with { db in
            #expect(try await db.schemaVersion() == Migrations.latestVersion)
            #expect(try await db.migrate().isEmpty)
            // A second process bootstrapping the same database changes nothing either.
            let other = Database(url: StoreTestDB.url)
            #expect(await other.bootstrap(startServer: false) == .ready)
            #expect(try await other.schemaVersion() == Migrations.latestVersion)
            await other.close()
            let indexes = try await db.client().query(
                "SELECT indexname FROM pg_indexes WHERE tablename = 'transcripts' ORDER BY 1").collect()
            let names = try indexes.map { try $0.decode(String.self) }
            #expect(names.contains("transcripts_created_at_idx"))
            #expect(names.contains("transcripts_final_text_fts_idx"))
        }
    }

    @Test func insertGetSearchDelete() async throws {
        try await StoreTestDB.with { db in
            let store = TranscriptStore(db: db)
            let a = transcript("The runners were running late to the harbor", minutesAgo: 30, app: "Notes")
            let b = transcript("Deploy it with /use-subs and check the dashboard", minutesAgo: 20, app: "Terminal")
            var c = transcript("Lunch at noon?", minutesAgo: 10, app: "Messages")
            c.corrections = [Correction(from: "lunch", to: "Lunch", kind: .manual)]
            for t in [a, b, c] { #expect(try await store.insert(t)) }
            #expect(try await store.insert(a) == false) // same id: ignored

            let got = try #require(try await store.get(id: c.id))
            #expect(got.finalText == c.finalText)
            #expect(got.corrections == c.corrections)
            #expect(got.appName == "Messages")
            #expect(abs(got.createdAt.timeIntervalSince(c.createdAt)) < 0.001)
            #expect(try await store.latest().first?.id == c.id)

            // Full text with stemming, then the substring fallback for partial words and slash commands.
            #expect(try await store.search(query: "run").items.map(\.id) == [a.id])
            #expect(try await store.search(query: "dashb").items.map(\.id) == [b.id])
            #expect(try await store.search(query: "/use-subs").items.map(\.id) == [b.id])
            #expect(try await store.search(query: "100%").items.isEmpty) // % is literal
            #expect(try await store.search(app: "terminal").items.map(\.id) == [b.id])
            #expect(try await store.search(app: "com.example.notes").items.map(\.id) == [a.id])
            let window = try await store.search(since: Date().addingTimeInterval(-25 * 60),
                                                until: Date().addingTimeInterval(-15 * 60))
            #expect(window.items.map(\.id) == [b.id])

            // Cursor paging walks newest to oldest without repeats.
            let first = try await store.search(limit: 2)
            #expect(first.items.map(\.id) == [c.id, b.id])
            let cursor: String = try #require(first.nextCursor)
            let second = try await store.search(limit: 2, cursor: cursor)
            #expect(second.items.map(\.id) == [a.id])
            #expect(second.nextCursor == nil)

            #expect(try await store.updateFinal(id: a.id, finalText: "fixed", corrections: []))
            #expect(try await store.get(id: a.id)?.rawText == a.rawText) // raw text is kept

            let md = try await store.export(format: .md)
            #expect(md.contains("## ") && md.contains("(ET)") && md.contains("· Messages"))
            let jsonl = try await store.export(format: .jsonl)
            let lines = jsonl.split(separator: "\n")
            #expect(lines.count == 3)
            #expect(try UtterJSON.decoder().decode(Transcript.self, from: Data(lines[0].utf8)).id == a.id)

            #expect(try await store.delete(id: b.id))
            #expect(try await store.delete(id: b.id) == false)
            #expect(try await store.get(id: b.id) == nil)
        }
    }

    @Test func retentionByAge() async throws {
        try await StoreTestDB.with { db in
            let store = TranscriptStore(db: db)
            let old = transcript("old", minutesAgo: 20 * 24 * 60)
            let recent = transcript("recent", minutesAgo: 17 * 24 * 60)
            let now = transcript("now")
            for t in [old, recent, now] { try await store.insert(t) }
            let result = try await Retention(db: db).prune(maxAgeDays: 18, maxBytes: 0)
            #expect(result.deletedByAge == 1)
            #expect(result.deletedBySize == 0)
            #expect(try await store.get(id: old.id) == nil)
            #expect(try await store.get(id: recent.id) != nil)
        }
    }

    @Test func retentionBySizeDeletesOldestFirst() async throws {
        try await StoreTestDB.with { db in
            let store = TranscriptStore(db: db)
            // ~10 KB of random hex per row, so the table really grows (it doesn't compress).
            var ids: [UUID] = []
            for i in 0..<60 {
                let text = (0..<280).map { _ in UUID().uuidString }.joined(separator: " ")
                let t = transcript(text, minutesAgo: Double(200 - i))
                try await store.insert(t)
                ids.append(t.id) // oldest first
            }
            let client = try await db.client()
            let before = try await Retention.databaseSize(client)
            let cap = before - 300_000
            let result = try await Retention(db: db).prune(maxAgeDays: 0, maxBytes: cap)
            #expect(result.deletedBySize > 0)
            #expect(result.deletedByAge == 0)
            #expect(result.vacuumed)
            #expect(result.databaseBytes <= cap)
            // What is left is exactly the newest rows.
            let left = try await store.search(limit: 1000).items.map(\.id)
            #expect(left.count == 60 - result.deletedBySize)
            #expect(Set(left) == Set(ids.suffix(left.count)))
        }
    }

    @Test func spoolDrainIsIdempotent() async throws {
        try await StoreTestDB.with { db in
            let dir = try StoreTestDB.scratchDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = TranscriptStore(db: db)
            let spool = Spool(url: dir.appendingPathComponent("spool.jsonl"))
            let a = transcript("first"), b = transcript("second")
            try await spool.append(a)
            try await spool.append(b)
            try await spool.append(a) // a retried append of the same transcript
            #expect(await spool.count() == 3)
            let mode = try FileManager.default.attributesOfItem(atPath: spool.url.path)[.posixPermissions] as? Int
            #expect(mode == 0o600)

            try await store.insert(b) // already made it once
            let report = try await spool.drainReport(into: store)
            #expect(report.lines == 3 && report.inserted == 1 && report.duplicates == 2 && report.rejected == 0)
            #expect(await spool.count() == 0)
            #expect(try await store.search().items.count == 2)

            // A torn line from a crashed writer is set aside, not lost, and doesn't swallow the next record.
            try Data("{\"id\":\"half".utf8).write(to: spool.url)
            let c = transcript("third")
            try await spool.append(c)
            let again = try await spool.drainReport(into: store)
            #expect(again.inserted == 1 && again.rejected == 1)
            #expect(try await store.get(id: c.id) != nil)
            #expect(FileManager.default.fileExists(atPath: spool.url.path + ".rejected"))
            #expect(try await spool.drain(into: store) == 0)
        }
    }

    @Test func dictionaryFixSemantics() async throws {
        try await StoreTestDB.with { db in
            let dir = try StoreTestDB.scratchDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let mirror = dir.appendingPathComponent("dictionary.json")
            let dict = DictionaryStore(db: db, mirrorURL: mirror)

            // fix creates the right term when missing, with the wrong spelling as heard-as.
            let created = try await dict.fix(wrong: "cooper netties", right: "Kubernetes")
            #expect(created.canonical == "Kubernetes" && created.heardAs == ["cooper netties"] && created.kind == .word)

            // ... and reuses it (case-insensitively) later, adding aliases once and bumping updatedAt.
            let again = try await dict.fix(wrong: "Cooper  Netties", right: "kubernetes")
            #expect(again.id == created.id && again.heardAs == ["cooper netties"])
            let more = try await dict.fix(wrong: "cube nettie", right: "Kubernetes")
            #expect(more.heardAs == ["cooper netties", "cube nettie"])
            #expect(more.updatedAt >= created.updatedAt)

            // A heard-as spelling belongs to one term: fixing it toward another term moves it.
            let command = try await dict.fix(wrong: "cube nettie", right: "/kube")
            #expect(command.kind == .command && command.heardAs == ["cube nettie"])
            #expect(try await dict.find("Kubernetes")?.heardAs == ["cooper netties"])

            // A disabled term comes back when fixed toward.
            var disabled = try #require(try await dict.find("/kube"))
            disabled.enabled = false
            try await dict.upsert(disabled)
            #expect(try await dict.fix(wrong: "cube", right: "/kube").enabled)

            await #expect(throws: StoreError.self) { try await dict.fix(wrong: "same", right: "same") }

            // The mirror follows every change.
            let mirrored = try UtterJSON.decoder().decode([DictionaryTerm].self, from: Data(contentsOf: mirror))
            #expect(Set(mirrored.map(\.canonical)) == ["/kube", "Kubernetes"])
            #expect(mirrored.first { $0.canonical == "/kube" }?.heardAs == ["cube nettie", "cube"])
            #expect(try await dict.addAlias("k eight s", to: "kubernetes").heardAs.contains("k eight s"))
            #expect(try await dict.remove(canonical: "/kube"))
            #expect(try await dict.remove(canonical: "/kube") == false)
            let after = try UtterJSON.decoder().decode([DictionaryTerm].self, from: Data(contentsOf: mirror))
            #expect(after.map(\.canonical) == ["Kubernetes"])
            #expect(try await dict.list().map(\.canonical) == ["Kubernetes"])
        }
    }

    @Test(.enabled(if: Backup.pgDumpPath() != nil)) func backupWritesAPgDumpArchive() async throws {
        try await StoreTestDB.with { db in
            try await TranscriptStore(db: db).insert(transcript("keep me"))
            let dir = try StoreTestDB.scratchDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let out = try await Backup.run(databaseURL: StoreTestDB.url, to: dir.appendingPathComponent("b.dump"))
            let head = try FileHandle(forReadingFrom: out).read(upToCount: 5)
            #expect(head == Data("PGDMP".utf8)) // custom-format archive magic
            let mode = try FileManager.default.attributesOfItem(atPath: out.path)[.posixPermissions] as? Int
            #expect(mode == 0o600)

            // The restore command uses the pg_restore next to that pg_dump, and it reads the archive back.
            let restore = Backup.restoreCommand(databaseURL: StoreTestDB.url, dump: out)
            let tool = (Backup.pgDumpPath()! as NSString).deletingLastPathComponent + "/pg_restore"
            #expect(restore == "\(tool) --clean --if-exists -d \(StoreTestDB.name) \(out.path)")
            let list = Process()
            list.executableURL = URL(fileURLWithPath: tool)
            list.arguments = ["-l", out.path]
            list.standardOutput = FileHandle.nullDevice
            try list.run()
            list.waitUntilExit()
            #expect(list.terminationStatus == 0)
        }
    }

    @Test func restoreCommandQuotesPathsWithSpaces() {
        let cmd = Backup.restoreCommand(databaseURL: "postgres://localhost:5432/utter", dump: URL(fileURLWithPath: "/tmp/my backups/u.dump"))
        #expect(cmd.hasSuffix(" --clean --if-exists -d utter '/tmp/my backups/u.dump'"))
    }

    @Test func historyServiceRecordsAndFixesLast() async throws {
        try await StoreTestDB.drop()
        let dir = try StoreTestDB.scratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = HistoryService(databaseURL: StoreTestDB.url, spoolURL: dir.appendingPathComponent("spool.jsonl"),
                                     mirrorURL: dir.appendingPathComponent("dictionary.json"))
        // Before start() the database is "down": the transcript goes to the spool, then start() drains it.
        let early = transcript("spooled first", minutesAgo: 1)
        #expect(await service.record(early) == .spooled)
        #expect(await service.start(startServer: false) == .ready)
        // start() and the reconnect that record() kicked off may share the drain; give it a moment.
        for _ in 0..<40 where await service.spool.count() > 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(await service.spool.count() == 0)
        let t = transcript("ship it to cooper netties", raw: "ship it to cooper netties")
        #expect(await service.record(t) == .stored)

        let status = await service.status()
        #expect(status.reachable && status.rowCount == 2 && status.spoolLines == 0)
        #expect(status.schemaVersion == Migrations.latestVersion && status.newest != nil)

        let fixed = try await service.fix(wrong: "cooper netties", right: "Kubernetes", applyToLast: true)
        #expect(fixed.term.canonical == "Kubernetes")
        #expect(fixed.transcript?.id == t.id)
        #expect(fixed.transcript?.finalText == "ship it to Kubernetes")
        #expect(try await service.transcripts.get(id: t.id)?.finalText == "ship it to Kubernetes")
        #expect(try await service.transcripts.get(id: t.id)?.rawText == "ship it to cooper netties")

        // The re-run follows dictionary.phonetic: off, a near miss by sound stays as heard.
        let near = transcript("ping XLine now", raw: "ping XLine now")
        #expect(await service.record(near) == .stored)
        let off = try await service.fix(wrong: "exa lean", right: "Exaline", applyToLast: true, phonetic: false)
        #expect(off.transcript?.finalText == "ping XLine now")
        let on = try await service.fix(wrong: "exa lean", right: "Exaline", applyToLast: true, phonetic: true)
        #expect(on.transcript?.finalText == "ping Exaline now")
        await service.close()
        try await StoreTestDB.drop()
    }
}

@Suite("Store (no database)")
struct StoreOfflineTests {
    @Test func parsesDatabaseURLs() throws {
        let plain = try DatabaseLocation(url: "postgres://localhost:5432/utter")
        #expect(plain.host == "localhost" && plain.port == 5432 && plain.database == "utter")
        #expect(plain.user == NSUserName() && plain.isLocal && !plain.requireTLS)
        let full = try DatabaseLocation(url: "postgresql://me:secret@db.example.org:6543/hist?sslmode=require")
        #expect(full.user == "me" && full.password == "secret" && full.port == 6543 && full.requireTLS)
        #expect(!full.isLocal && !full.redacted.contains("secret"))
        #expect(throws: UtterError.self) { try DatabaseLocation(url: "mysql://localhost/utter") }
    }

    @Test func unreachableServerIsUnavailableNotAnError() async {
        // Nothing listens on port 1; startServer is off so the test never touches brew.
        let db = Database(url: "postgres://localhost:1/utter")
        guard case .unavailable = await db.bootstrap(startServer: false) else {
            Issue.record("expected .unavailable")
            return
        }
        await #expect(throws: UtterError.self) { try await TranscriptStore(db: db).latest() }
    }

    @Test func jsonlDatesCarryTheEasternOffset() throws {
        // 03:30:00.123 UTC on Dec 18 is 10:30 PM EST on Dec 17; in July New York is on EDT.
        let winter = Transcript(createdAt: Date(timeIntervalSince1970: 1_797_564_600.123), rawText: "a", finalText: "late",
                                engine: "whisper", model: "m", audioMs: 1, latencyMs: 1)
        var summer = winter
        summer.createdAt = Date(timeIntervalSince1970: 1_784_341_800)
        let lines = try TranscriptStore.jsonl([winter, summer]).split(separator: "\n").map(String.init)
        #expect(lines[0].contains("\"createdAt\":\"2026-12-17T22:30:00.123-05:00\""))
        #expect(lines[1].contains("\"createdAt\":\"2026-07-17T22:30:00.000-04:00\""))
        #expect(!lines.joined().contains("Z\""))
        let back = try UtterJSON.decoder().decode(Transcript.self, from: Data(lines[0].utf8))
        #expect(back.createdAt == winter.createdAt.roundedToMilliseconds())
    }

    @Test func markdownGroupsByEasternDay() {
        // 03:30 UTC on Dec 18 is still Dec 17 in New York.
        let late = Transcript(createdAt: Date(timeIntervalSince1970: 1_797_564_600), rawText: "a", finalText: "late",
                              engine: "whisper", model: "m", audioMs: 1, latencyMs: 1, appName: "Notes")
        let md = TranscriptStore.markdown([late])
        #expect(md.contains("## Thursday, December 17, 2026 (ET)"))
        #expect(md.contains("- **10:30 PM · Notes**: late"))
    }
}
