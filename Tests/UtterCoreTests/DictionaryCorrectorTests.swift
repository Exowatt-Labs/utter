// Utter's dictionary terms through the public Corrector.

import Foundation
import Testing
@testable import UtterCore

private func word(_ canonical: String, _ heardAs: [String] = [], enabled: Bool = true) -> DictionaryTerm {
    DictionaryTerm(canonical: canonical, heardAs: heardAs, kind: .word, enabled: enabled)
}

private func command(_ canonical: String, _ heardAs: [String] = []) -> DictionaryTerm {
    DictionaryTerm(canonical: canonical, heardAs: heardAs, kind: .command)
}

@Suite struct DictionaryCorrectorTests {
    let corrector = Corrector(terms: [
        word("Kubernetes", ["cooper netties"]),
        word("Exaline"),
        word("Feedz"),
        word("Mac mini", ["mack mini"]),
        word("Velorum", enabled: false),
        command("/run-tests"),
        command("/jiv", ["jab"]),
        command("deploy-app"),
        command("skill:checkin"),
    ])

    @Test func heardAsSpellings() {
        let r = corrector.correct("deploy it on cooper netties, then the mack mini.")
        #expect(r.text == "deploy it on Kubernetes, then the Mac mini.")
        #expect(r.corrections == [
            Correction(from: "cooper netties", to: "Kubernetes", kind: .alias),
            Correction(from: "mack mini", to: "Mac mini", kind: .alias),
        ])
    }

    @Test func nearMissesBySound() {
        let r = corrector.correct("the XLine team and XALINE")
        #expect(r.text == "the Exaline team and Exaline")
        #expect(r.corrections.map(\.kind) == [.phonetic, .phonetic])
    }

    @Test func neverChangesCommonWordsBySound() {
        #expect(corrector.correct("look on feeds").text == "look on feeds")
    }

    @Test func spokenSlashCommandsOnlyForKnownCommands() {
        #expect(corrector.correct("slash run tests now").text == "/run-tests now")
        #expect(corrector.correct("forward slash jive").text == "/jiv")
        #expect(corrector.correct("for slash deploy app please").text == "/deploy-app please")
        #expect(corrector.correct("slash skill check in").text == "/skill:checkin")
        #expect(corrector.correct("slash check in").text == "/checkin")
        #expect(corrector.correct("his slash her thing").text == "his slash her thing")
        #expect(corrector.correct("slash run tests").corrections == [Correction(from: "slash run tests", to: "/run-tests", kind: .command)])
    }

    @Test func commandsAreNeverMatchedBySoundOutsideSlash() {
        #expect(corrector.correct("run tests now").text == "run tests now")
        #expect(corrector.correct("the jiv thing").text == "the jiv thing")
    }

    @Test func aCommandsHeardAsWorksAfterSlashAndOnItsOwn() {
        #expect(corrector.correct("slash jab").text == "/jiv")
        #expect(corrector.correct("use jab here").text == "use /jiv here")
    }

    @Test func disabledTermsDoNothing() {
        #expect(corrector.correct("the velorum model").text == "the velorum model")
        #expect(Corrector(terms: [word("Velorum")]).correct("the velorum model").text == "the Velorum model")
    }

    @Test func phoneticOffKeepsHeardAsAndCommands() {
        let c = Corrector(terms: [word("Exaline", ["exa lean"]), command("/jiv")], phonetic: false)
        #expect(c.correct("XLine and exa lean, slash jiv").text == "XLine and Exaline, /jiv")
    }

    @Test func emptyDictionaryAndEmptyText() {
        #expect(Corrector(terms: []).correct("slash run tests").text == "slash run tests")
        #expect(corrector.correct("").text == "")
        #expect(corrector.correct("  \n ").text == "  \n ")
    }
}
