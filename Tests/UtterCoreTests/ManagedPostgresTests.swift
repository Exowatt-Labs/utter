import Foundation
import Testing
@testable import UtterCore

@Suite struct ManagedPostgresTests {
    @Test func emptyURLMeansUttersOwnServer() throws {
        for url in ["", "  ", "managed"] {
            let l = try DatabaseLocation(url: url)
            #expect(l.isManaged && l.isLocal && l.database == "utter" && l.password == nil)
            #expect(l.host == ManagedPostgres.socketDirectory)
            #expect(l.redacted.hasPrefix("Utter's Postgres ("))
        }
        let server = try DatabaseLocation(url: "postgres://localhost:5432/utter")
        #expect(!server.isManaged && server.host == "localhost")
    }

    @Test func socketLivesInApplicationSupportAndFitsSunPath() {
        #expect(ManagedPostgres.socketPath.hasPrefix(Paths.appSupport.path))
        #expect(ManagedPostgres.socketPath.hasSuffix("/Postgres/.s.PGSQL.5432"))
        #expect(ManagedPostgres.dataDir.path.hasPrefix(ManagedPostgres.root.path))
    }

    @Test func configDefaultsToManagedAndStillTakesURLs() throws {
        var c = Config()
        #expect(c.history.databaseURL == "")
        #expect(c.problems().isEmpty)
        try c.set("history.databaseURL", "postgres://db.example:5432/utter")
        try c.set("history.databaseURL", "")
        #expect(throws: (any Error).self) { try c.set("history.databaseURL", "mysql://x") }
    }

    @Test func restoreCommandPointsAtTheSocket() {
        let cmd = Backup.restoreCommand(databaseURL: "", dump: URL(fileURLWithPath: "/tmp/u.dump"))
        #expect(cmd.contains("-h '\(ManagedPostgres.socketDirectory)'") || cmd.contains("-h \(ManagedPostgres.socketDirectory)"))
        #expect(cmd.contains("-d utter"))
    }
}
