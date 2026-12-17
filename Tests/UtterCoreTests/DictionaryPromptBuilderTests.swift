// Utter's dictionary terms into decode-time hints.

import Foundation
import Testing
@testable import UtterCore

private func word(_ canonical: String, _ heardAs: [String] = [], enabled: Bool = true) -> DictionaryTerm {
    DictionaryTerm(canonical: canonical, heardAs: heardAs, kind: .word, enabled: enabled)
}

private func command(_ canonical: String, _ heardAs: [String] = []) -> DictionaryTerm {
    DictionaryTerm(canonical: canonical, heardAs: heardAs, kind: .command)
}

@Suite struct DictionaryPromptBuilderTests {
    private func at(_ t: DictionaryTerm, _ seconds: TimeInterval) -> DictionaryTerm {
        var t = t
        t.updatedAt = Date(timeIntervalSince1970: seconds)
        return t
    }

    @Test func mostRecentFirstCommandsWithSlashCapped() {
        let hints = PromptBuilder.hints(for: [
            at(word("Kubernetes"), 10),
            at(command("run-tests"), 30),
            at(word("Exaline"), 20),
            at(command("/jiv"), 40),
            at(word("Velorum", enabled: false), 50),
            at(word("exaline"), 5),
        ], maxTerms: 3)
        #expect(hints.terms == ["/jiv", "/run-tests", "Exaline"])
        #expect(hints.text == "/jiv, /run-tests, Exaline.")
    }

    @Test func nothingToSay() {
        #expect(PromptBuilder.hints(for: [], maxTerms: 60) == PromptHints(terms: [], text: ""))
        #expect(PromptBuilder.hints(for: [word("Exaline")], maxTerms: 0).terms.isEmpty)
    }

    @Test func keepsTheWhisperPromptShort() {
        let terms = (0..<100).map { at(word("Term\(1000 + $0)xyz"), TimeInterval($0)) }
        let hints = PromptBuilder.hints(for: terms, maxTerms: 80)
        #expect(hints.terms.count == 80)
        #expect(hints.terms.first == "Term1099xyz")
        #expect(hints.text.count <= PromptBuilder.textMaxCharacters)
        #expect(hints.text.hasPrefix("Term1099xyz, Term1098xyz"))
        #expect(hints.text.hasSuffix("."))
    }
}
