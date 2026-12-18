// The casing step Corrector runs after the ported passes (Casing.swift).

import Foundation
import Testing
@testable import UtterCore

private func word(_ canonical: String, _ heardAs: [String] = [], enabled: Bool = true) -> DictionaryTerm {
    DictionaryTerm(canonical: canonical, heardAs: heardAs, kind: .word, enabled: enabled)
}

@Suite struct DictionaryCasingTests {
    let corrector = Corrector(terms: [
        word("NovaDB"),
        word("Zorblex"),
        word("QXR"),
        word("IT"),
        word("Comet"),
        word("Night Owl"),
        word("Quillo", enabled: false),
        DictionaryTerm(canonical: "/deploy-app", kind: .command),
    ])

    @Test func theWordListIsWhatTheTestsAssume() {
        #expect(CommonWords.contains("comet") && CommonWords.contains("it") && CommonWords.contains("night"))
        #expect(!CommonWords.contains("zorblex") && !CommonWords.contains("novadb") && !CommonWords.contains("qxr"))
    }

    @Test func putsBackATermsOwnCase() {
        #expect(corrector.correct("ship novadb and ZORBLEX to qxr").text == "ship NovaDB and Zorblex to QXR")
        // With sound matching on, the ported pass already respells plainly cased words; off, this step does.
        let r = Corrector(terms: [word("NovaDB"), word("Zorblex"), word("QXR")], phonetic: false)
            .correct("ship novadb and ZORBLEX to qxr")
        #expect(r.text == "ship NovaDB and Zorblex to QXR")
        #expect(r.corrections == [
            Correction(from: "novadb", to: "NovaDB", kind: .casing),
            Correction(from: "ZORBLEX", to: "Zorblex", kind: .casing),
            Correction(from: "qxr", to: "QXR", kind: .casing),
        ])
    }

    @Test func wordsCasedOnPurposeInsideATermAreFixedToo() {
        // The ported corrector leaves "novaDb" alone (it looks cased on purpose); the term says otherwise.
        #expect(corrector.correct("the novaDb cluster").text == "the NovaDB cluster")
    }

    @Test func commonWordsKeepTheirCase() {
        #expect(corrector.correct("a comet and it works").text == "a comet and it works")
        #expect(corrector.correct("It is fine").text == "It is fine")
        #expect(corrector.correct("Comet").corrections.isEmpty)
    }

    @Test func slashCommandsAndPhrases() {
        #expect(corrector.correct("run /Deploy-App now").text == "run /deploy-app now")
        #expect(corrector.correct("deploy-app stays").text == "deploy-app stays")
        #expect(corrector.correct("a night owl here").text == "a Night Owl here")
        // Not across punctuation or a line break.
        #expect(corrector.correct("late night, owl").text == "late night, owl")
        #expect(corrector.correct("night\nowl").text == "night\nowl")
    }

    @Test func keepsPunctuationAndPossessives() {
        #expect(corrector.correct("(novadb's) index.").text == "(NovaDB's) index.")
        #expect(corrector.correct("see novadb.io").text == "see novadb.io")
    }

    @Test func joinsATermTheEngineSplitWithAHyphenOrADot() {
        let r = corrector.correct("ask zor-blex and Nova-DB's team, not novadb.io or co-met")
        #expect(r.text == "ask Zorblex and NovaDB's team, not novadb.io or co-met")
        #expect(r.corrections == [
            Correction(from: "zor-blex", to: "Zorblex", kind: .alias),
            Correction(from: "Nova-DB's", to: "NovaDB's", kind: .alias),
        ])
        #expect(corrector.correct("zor-blexx and co-op").text == "zor-blexx and co-op")
    }

    @Test func disabledTermsAndAlreadyRightTextDoNothing() {
        #expect(corrector.correct("quillo").text == "quillo")
        #expect(corrector.correct("NovaDB and Zorblex").corrections.isEmpty)
    }

    @Test func runsWithPhoneticMatchingOff() {
        let c = Corrector(terms: [word("NovaDB")], phonetic: false)
        #expect(c.correct("novadb").text == "NovaDB")
    }
}
