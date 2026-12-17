// The corrector's behaviour, case for case with the TypeScript tests it was ported from (names
// replaced by the made-up vocabulary in DictionaryFixtures.swift).

import Testing
@testable import UtterCore

private func fix(_ text: String, _ dict: CompiledDictionary = NeutralVocabulary.fixture, bySound: Bool = true) -> String {
    Correct.run(text, dict, bySound: bySound).text
}

@Suite struct DictionaryHeardAsTests {
    @Test func replacesBuiltInOnesKeepingCaseAndPunctuation() {
        #expect(fix("like quiche, J I V and all the exalean stuff.") == "like qix, Jiv and all the Exaline stuff.")
        #expect(fix("(exalean)") == "(Exaline)")
        #expect(fix("the exalean’s site") == "the Exaline’s site")
    }

    @Test func matchesWholePhrasesWordForWord() {
        #expect(fix("the conversations in Kicks Remote in the iOS app") == "the conversations in qix remote in the iOS app")
        #expect(fix("I'm on rail gate, and Rail Gait too") == "I'm on Railgate, and Railgate too")
        #expect(fix("my AWS L box. Um") == "my AWS labbox. Um")
        // Not across punctuation: "kicks, remote" is two thoughts.
        #expect(fix("kicks, remote") == "kicks, remote")
        // A phrase alias needs every word: "kicks" alone stays.
        #expect(fix("the kicks alarm") == "the kicks alarm")
    }

    @Test func appliesYoursEvenToAnOrdinaryWordAndYoursWin() {
        let mine = NeutralVocabulary.dictionary(words: [
            .init(text: "Feedz", heardAs: ["feeds"]),
            .init(text: "qix", heardAs: ["six sessions"]),
            .init(text: "Qix Labs", heardAs: ["kicks remote"]),
        ])
        #expect(fix("we nuke the feeds groups", mine) == "we nuke the Feedz groups")
        #expect(fix("a bunch of six sessions crashing", mine) == "a bunch of qix crashing")
        #expect(fix("in kicks remote", mine) == "in Qix Labs")
    }

    @Test func leavesTextAloneWhenNothingMatches() {
        #expect(fix("  First line.\n\nSecond   line, with  spaces. ") == "  First line.\n\nSecond   line, with  spaces. ")
        #expect(fix("") == "")
    }
}

@Suite struct DictionaryNearMissTests {
    @Test(arguments: [
        ("the area that is XLine and then", "the area that is Exaline and then"),
        ("signed into XLINE? Um", "signed into Exaline? Um"),
        ("There should be XALine space", "There should be Exaline space"),
        ("the autonomous arcodine vehicles", "the autonomous Arcodyne vehicles"),
        ("powered by victa.", "powered by Vikta."),
        ("any Jiv Ultra or Chiv Ultrafast", "any Jiv Ultra or Jiv Ultrafast"),
        ("My kix on the latest session", "My qix on the latest session"),
        ("the postgrass database", "the Postgres database"),
        ("stuff like Dubang and", "stuff like DubLang and"),
        ("from XA Tree, the repo", "from ExaTree, the repo"),
        ("from X A tree, the repo", "from ExaTree, the repo"),
        ("like Ultra Star XATE or whatever", "like Ultra Star ExaTree or whatever"),
        ("Hello Mr. Skyforge.", "Hello Mr. SkyForge."),
        ("the velorum model", "the Velorum model"),
        ("run it on JIV", "run it on Jiv"),
        ("our exalines", "our Exalines"),
        ("There should be XALine space", "There should be Exaline space"),
    ])
    func fixes(heard: String, want: String) {
        #expect(fix(heard) == want)
    }

    @Test(arguments: [
        "Ping me when it is spec online.",
        "look on feeds or wherever Alex put it",
        "a bunch of six sessions crashing",
        "we should have Jive in there",
        "coordinate over features with calling.",
        "There are several novel granite mango cards.",
        "at quick step, a roll out",
        "Can you also iMessage it to Quinn? Thank you.",
        "everyone who has SSO, AWS and QMS access",
        "We need to make the OpalStar API adaptable",
        "the railgate0 interface",
        "Do the spero NOW and the Andrew one.",
        "dimorphos, lobomorph, Sundog and Sublimate",
        "the ops team checked the ips",
        "Sned me the Mang link.",
    ])
    func keeps(text: String) {
        #expect(fix(text) == text)
    }

    @Test func keepsPluralsAndPossessives() {
        #expect(fix("the labboxes and the Exaline’s office") == "the labboxes and the Exaline’s office")
        #expect(fix("dublang's docs") == "DubLang's docs")
    }

    @Test func lowercaseFolderAndCommandNamesNeverChangeWhatWasHeard() {
        // "jivplayground" and "gridbots" are folder names here; the spoken forms stay.
        #expect(fix("Jivplayground and Gridbots") == "Jivplayground and GridBots")
    }

    @Test func onlyFixesHeardAsSpellingsAndCommandsWithoutSound() {
        #expect(fix("el exalean y XLine", bySound: false) == "el Exaline y XLine")
        #expect(fix("usa slash use nova", bySound: false) == "usa /use-nova")
    }

    @Test func reportsEveryChange() {
        let r = Correct.run("forward slash Jive mobile on the exalean XLine", NeutralVocabulary.fixture)
        #expect(r.text == "/jiv-mobile on the Exaline Exaline")
        #expect(r.changes == [
            .init(from: "forward slash Jive mobile", to: "/jiv-mobile", kind: .command),
            .init(from: "exalean", to: "Exaline", kind: .alias),
            .init(from: "XLine", to: "Exaline", kind: .word),
        ])
    }
}

@Suite struct DictionarySlashCommandTests {
    @Test(arguments: [
        ("forward slash Jive mobile", "/jiv-mobile"),
        ("Forward slash Jiv mobile.", "/jiv-mobile."),
        ("slash use nova", "/use-nova"),
        ("slash use Nova max on this", "/use-nova max on this"),
        ("sometimes I'll say forward slash Jive and", "sometimes I'll say /jiv and"),
        ("use for slash JIV chiv to go look", "use /jiv Jiv to go look"),
        ("research on this for Sash run tests and", "research on this /run-tests and"),
        ("about the saves and everything/run – tests. Go !", "about the saves and everything /run-tests. Go !"),
        ("/run – tests", "/run-tests"),
        ("/ jiv check the trip", "/jiv check the trip"),
        ("slash new", "/new"),
        ("slash compact now", "/compact now"),
        ("slash build v two", "/build-v2"),
        ("slash generate qix changelog", "/generate-qix-changelog"),
        ("slash make report on this", "/make-report on this"),
    ])
    func commands(heard: String, want: String) {
        #expect(fix(heard) == want)
    }

    @Test func writesSkillPrefixWhenAnotherCommandHasTheBareName() {
        let d = CompiledDictionary(words: [], sources: [
            .init(name: "mac", commands: [
                .init(name: "skill:checkin", source: .skill),
                .init(name: "checkin", source: .prompt),
                .init(name: "skill:use-nova", source: .skill),
            ]),
        ], seed: NeutralVocabulary.seed)
        #expect(fix("slash check in", d) == "/checkin")
        #expect(fix("slash skill check in", d) == "/skill:checkin")
        #expect(fix("slash use nova", d) == "/use-nova")
    }

    @Test func leavesSlashAloneWhenNothingLikeACommandFollows() {
        #expect(fix("his slash her thing") == "his slash her thing")
        #expect(fix("input/output and and/or") == "input/output and and/or")
        #expect(fix("forward slash Jive") == "/jiv")
        #expect(fix("forward slash Jive mobile", CompiledDictionary(words: [], sources: [], seed: NeutralVocabulary.seed)) == "forward slash Jive mobile")
    }

    @Test func doesNotTouchAPathOrURL() {
        #expect(fix("see https://example.com/jiv and /tmp/use") == "see https://example.com/jiv and /tmp/use")
    }

    @Test func doesNotRunTheCommandNameThroughTheWordFixes() {
        #expect(fix("slash jiv") == "/jiv")
    }
}
