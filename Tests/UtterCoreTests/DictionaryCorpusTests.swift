// The corrector on a dictation corpus (DictionaryFixtures.swift): nothing that must stay may
// change, every fix the dictionary is meant to make must land, known misses stay as heard.

import Testing
@testable import UtterCore

@Suite struct DictionaryCorpusTests {
    enum Outcome { case fixed, missed, wrong, kept }

    static func outcome(_ c: NeutralCorpus.Case, _ got: String) -> Outcome {
        if c.want == c.heard { return got == c.heard ? .kept : .wrong }
        if got == c.want { return .fixed }
        return got == c.heard ? .missed : .wrong
    }

    @Test(arguments: NeutralCorpus.cases)
    func changesNothingThatShouldStayAndMakesEveryIntendedFix(_ c: NeutralCorpus.Case) {
        let got = Correct.run(c.heard, NeutralVocabulary.fixture).text
        #expect(got == (c.miss ? c.heard : c.want))
    }

    @Test func precisionAndRecall() {
        let results = NeutralCorpus.cases.map { c in (c, Self.outcome(c, Correct.run(c.heard, NeutralVocabulary.fixture).text)) }
        let toFix = results.filter { $0.0.want != $0.0.heard }
        let fixed = toFix.filter { $0.1 == .fixed }.count
        #expect(results.filter { $0.1 == .wrong }.isEmpty)
        #expect(Double(fixed) / Double(toFix.count) >= 0.85)
    }
}
