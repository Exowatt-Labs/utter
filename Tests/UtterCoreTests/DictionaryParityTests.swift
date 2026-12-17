// Parity with the TypeScript corrector this code was ported from, on its own fixtures. The fixture
// is not in this repository (it holds one team's vocabulary); export it from the TS sources as
// JSON and point UTTER_PARITY_FIXTURE at it. Without the variable these tests are skipped.
//
// Fixture shape: { seed: [Word], dicts: {name: {words: [Word], hubs: [Source]}},
//   corpus: [{heard, want, miss?, got, corrections}], unit: [{dict, input, want, english?, corrections}],
//   bench: [{file, id, hyp, got, corrections}], phonetic: [{w, spelling, key, common}],
//   commonWordCount, fixtureSummary: {counts, contextualStrings, commands, terms} }
// where Word = {text, heardAs?}, Source = {name, commands: [{name, source}], models, folders}
// and corrections = [{from, to, kind: command|alias|word}].

import Foundation
import Testing
@testable import UtterCore

private struct Fixture: Decodable {
    struct Word: Decodable { var text: String; var heardAs: [String]? }
    struct Source: Decodable { var name: String; var commands: [Vocabulary.Command]; var models: [String]; var folders: [String] }
    struct Dict: Decodable { var words: [Word]; var hubs: [Source] }
    struct Change: Decodable, Equatable { var from: String; var to: String; var kind: String }
    struct CorpusCase: Decodable { var heard: String; var want: String; var miss: Bool?; var got: String; var corrections: [Change] }
    struct UnitCase: Decodable { var dict: String; var input: String; var want: String; var english: Bool?; var corrections: [Change] }
    struct BenchRow: Decodable { var file: String; var id: String; var hyp: String; var got: String; var corrections: [Change] }
    struct Sound: Decodable { var w: String; var spelling: String; var key: String; var common: Bool }
    struct Summary: Decodable {
        struct Command: Decodable, Equatable { var norm: String; var output: String; var words: Int }
        struct Term: Decodable, Equatable { var text: String; var norm: String; var source: String }
        var counts: [String: Int]
        var contextualStrings: [String]
        var commands: [Command]
        var terms: [Term]
    }

    var seed: [Word]
    var dicts: [String: Dict]
    var corpus: [CorpusCase]
    var unit: [UnitCase]
    var bench: [BenchRow]
    var phonetic: [Sound]
    var commonWordCount: Int
    var fixtureSummary: Summary

    static let path = ProcessInfo.processInfo.environment["UTTER_PARITY_FIXTURE"]

    static let loaded: Fixture? = {
        guard let path, !path.isEmpty else { return nil }
        let data = try! Data(contentsOf: URL(fileURLWithPath: path))
        return try! JSONDecoder().decode(Fixture.self, from: data)
    }()

    func compiled(_ name: String) -> CompiledDictionary {
        let d = dicts[name]!
        let word = { (w: Word) in Vocabulary.Word(text: w.text, heardAs: w.heardAs ?? []) }
        return CompiledDictionary(
            words: d.words.map(word),
            sources: d.hubs.map { Vocabulary.Source(name: $0.name, commands: $0.commands, models: $0.models, folders: $0.folders) },
            seed: seed.map(word))
    }
}

private func changes(_ r: (text: String, changes: [Correct.Change])) -> [Fixture.Change] {
    r.changes.map { Fixture.Change(from: $0.from, to: $0.to, kind: $0.kind.rawValue) }
}

@Suite(.enabled(if: Fixture.path != nil, "set UTTER_PARITY_FIXTURE to run"))
struct DictionaryParityTests {
    @Test func wordListAndSounds() throws {
        let f = try #require(Fixture.loaded)
        #expect(CommonWords.count == f.commonWordCount)
        for s in f.phonetic {
            #expect(Phonetic.soundSpelling(s.w) == s.spelling, "\(s.w)")
            #expect(Phonetic.soundKey(s.w) == s.key, "\(s.w)")
            #expect(CommonWords.contains(s.w) == s.common, "\(s.w)")
        }
    }

    @Test func compiledFixture() throws {
        let f = try #require(Fixture.loaded)
        let d = f.compiled("fixture")
        let names = ["user", "seed", "model", "command", "host", "folder"]
        #expect(Dictionary(uniqueKeysWithValues: d.counts.map { (names[$0.key.rawValue], $0.value) }) == f.fixtureSummary.counts)
        #expect(d.contextualStrings == f.fixtureSummary.contextualStrings)
        #expect(d.commands.map { Fixture.Summary.Command(norm: $0.norm, output: $0.output, words: $0.words) } == f.fixtureSummary.commands)
        #expect(d.termOrder.map { d.terms[$0]! }.map { Fixture.Summary.Term(text: $0.text, norm: $0.norm, source: names[$0.source.rawValue]) }
            == f.fixtureSummary.terms)
    }

    @Test func corpus() throws {
        let f = try #require(Fixture.loaded)
        let d = f.compiled("fixture")
        for c in f.corpus {
            let r = Correct.run(c.heard, d)
            #expect(r.text == c.got, "\(c.heard)")
            #expect(changes(r) == c.corrections, "\(c.heard)")
            // The TS test's own bar: every intended fix lands, nothing else changes.
            if c.want == c.heard || c.miss != true { #expect(r.text == c.want, "\(c.heard)") }
            if c.miss == true { #expect(r.text == c.heard, "\(c.heard)") }
        }
    }

    @Test func unitCases() throws {
        let f = try #require(Fixture.loaded)
        var cache: [String: CompiledDictionary] = [:]
        for c in f.unit {
            let d = cache[c.dict] ?? f.compiled(c.dict)
            cache[c.dict] = d
            let r = Correct.run(c.input, d, bySound: c.english != false)
            #expect(r.text == c.want, "\(c.input)")
            #expect(changes(r) == c.corrections, "\(c.input)")
        }
    }

    @Test func benchTranscripts() throws {
        let f = try #require(Fixture.loaded)
        let d = f.compiled("bench")
        var same = 0
        for row in f.bench {
            let r = Correct.run(row.hyp, d)
            #expect(r.text == row.got, "\(row.file) \(row.id)")
            #expect(changes(r) == row.corrections, "\(row.file) \(row.id)")
            if r.text == row.got && changes(r) == row.corrections { same += 1 }
        }
        print("parity: bench \(same)/\(f.bench.count) identical")
    }
}
