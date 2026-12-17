// The dictionary's JSON mirror file.

import Foundation
import Testing
@testable import UtterCore

private func word(_ canonical: String, _ heardAs: [String] = [], enabled: Bool = true) -> DictionaryTerm {
    DictionaryTerm(canonical: canonical, heardAs: heardAs, kind: .word, enabled: enabled)
}

private func command(_ canonical: String, _ heardAs: [String] = []) -> DictionaryTerm {
    DictionaryTerm(canonical: canonical, heardAs: heardAs, kind: .command)
}

@Suite struct DictionaryMirrorTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("utter-mirror-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func roundTripsSortedAndPrivate() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let mirror = DictionaryMirror(url: dir.appendingPathComponent("sub/dictionary.json"))
        #expect(try mirror.read().isEmpty)
        // The file keeps milliseconds.
        let terms = [word("velorum", ["vel or um"]), command("/jiv"), word("Exaline")].map { t in
            var t = t
            t.createdAt = Date(timeIntervalSince1970: 1_800_000_000.125)
            t.updatedAt = Date(timeIntervalSince1970: 1_800_000_060.5)
            return t
        }
        try mirror.write(terms)
        try mirror.write(terms) // replaces in place
        let back = try mirror.read()
        #expect(back.map(\.canonical) == ["Exaline", "/jiv", "velorum"].sorted { $0.lowercased() < $1.lowercased() })
        #expect(Set(back.map(\.id)) == Set(terms.map(\.id)))
        #expect(back.first { $0.canonical == "velorum" } == terms[0])
        let attrs = try FileManager.default.attributesOfItem(atPath: mirror.url.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("sub").path) == ["dictionary.json"])
    }

    @Test func malformedFileThrows() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("dictionary.json")
        try Data("not json".utf8).write(to: url)
        #expect(throws: UtterError.self) { try DictionaryMirror(url: url).read() }
    }
}
