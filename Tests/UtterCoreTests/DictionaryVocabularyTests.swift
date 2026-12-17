// The word list, the sound keys and the compiled dictionary (the TypeScript vocabulary tests,
// with the made-up vocabulary of DictionaryFixtures.swift).

import Testing
@testable import UtterCore

@Suite struct DictionaryCommonWordsTests {
    @Test func knowsEverydayEnglishCapitalizedWordsAndFirstNamesNotMadeUpNames() {
        #expect(CommonWords.count > 60_000)
        for w in ["feeds", "five", "fire", "calling", "several", "ping", "deployment", "Monday", "Jeff", "Laura", "it's", "repos"] {
            #expect(CommonWords.contains(w), "\(w)")
        }
        for w in ["exaline", "xline", "arcodine", "jiv", "kix", "velorum", "victa", "minidb", "lapbox"] {
            #expect(!CommonWords.contains(w), "\(w)")
        }
    }
}

@Suite struct DictionarySoundTests {
    @Test func respellsAndKeysWordsByHowTheySound() {
        #expect(Phonetic.soundSpelling("XLine") == "eksline")
        #expect(Phonetic.soundSpelling("phi") == Phonetic.soundSpelling("fi"))
        #expect(Phonetic.soundSpelling("Chiv") == Phonetic.soundSpelling("Jiv"))
        #expect(Phonetic.soundKey("exalean") == Phonetic.soundKey("Exaline"))
        #expect(Phonetic.soundKey("postgrass") == Phonetic.soundKey("Postgres"))
        #expect(Phonetic.soundKey("Jive") == Phonetic.soundKey("Jiv"))
        #expect(Phonetic.soundSimilarity("XATree", "ExaTree") == 1)
        #expect(Phonetic.normalizeWord("Exa-Line's") == "exalines")
    }

    @Test func editDistance() {
        #expect(Phonetic.editDistance("", "abc") == 3)
        #expect(Phonetic.editDistance("kitten", "sitting") == 3)
        #expect(Phonetic.keyDeletions("abc") == ["bc", "ac", "ab"])
    }
}

@Suite struct DictionaryCompileTests {
    private func term(_ d: CompiledDictionary, _ norm: String) -> (String, Vocabulary.TermSource)? {
        d.terms[norm].map { ($0.text, $0.source) }
    }

    @Test func mergesYourWordsTheSeedAndEveryComputerYoursFirst() {
        let d = NeutralVocabulary.dictionary(words: [.init(text: "JIV", heardAs: ["Jive"]), .init(text: "Quillon")])
        // Your spelling wins over the built-in "Jiv".
        #expect(term(d, "jiv")! == ("JIV", .user))
        #expect(term(d, "exaline")! == ("Exaline", .seed))
        // Model name parts carry their proper spelling; folder and command parts are lowercase.
        #expect(term(d, "skyforge")! == ("SkyForge", .seed))
        #expect(term(d, "vantor")! == ("Vantor", .model))
        #expect(d.terms["jivplayground"]?.source == .folder)
        #expect(term(d, "minidb")! == ("MiniDB", .seed))
        // Ordinary words from names never become dictionary words.
        #expect(d.terms["mobile"] == nil)
        #expect(d.terms["report"] == nil)
        #expect(d.aliases["jive"] == [.init(tokens: ["jive"], text: "JIV", user: true)])
        #expect(d.aliases["kicks"]?.map(\.text) == ["qix mobile app", "qix remote"])
        #expect(d.counts == [.user: 2, .seed: NeutralVocabulary.seed.count, .model: 22, .command: 34, .host: 3, .folder: 37])
    }

    @Test func listsContextualStringsYoursTheSeedThenTheComputersAtMost100() {
        let d = NeutralVocabulary.dictionary(words: [.init(text: "Quillon")])
        #expect(d.contextualStrings.first == "Quillon")
        #expect(Array(d.contextualStrings[1..<4]) == ["qix", "qix remote", "qix mobile app"])
        #expect(d.contextualStrings.contains("GPT-9 Nova"))
        #expect(d.contextualStrings.count == Vocabulary.contextualStringsMax)
        #expect(Set(d.contextualStrings.map { $0.lowercased() }).count == d.contextualStrings.count)
    }

    @Test func turnsCommandNamesIntoSlashTargetsSkillsByLabelUnlessTaken() {
        let d = CompiledDictionary(words: [], sources: [
            .init(name: "mac", commands: [
                .init(name: "new", source: .builtin),
                .init(name: "skill:jiv-mobile", source: .skill),
                .init(name: "skill:checkin", source: .skill),
                .init(name: "checkin", source: .prompt),
            ]),
        ], seed: NeutralVocabulary.seed)
        #expect(d.commands.map(\.norm) == ["new", "skilljivmobile", "skillcheckin", "checkin", "jivmobile"])
        #expect(d.commands.map(\.output) == ["new", "skill:jiv-mobile", "skill:checkin", "checkin", "jiv-mobile"])
    }

    @Test func dedupesCommandsModelsAndFoldersAcrossComputers() {
        let d = CompiledDictionary(words: [], sources: [
            .init(name: "mac", models: ["Kodo K2"], folders: ["feedz"]),
            .init(name: "buildbox", models: ["Kodo K2"], folders: ["feedz"]),
        ], seed: NeutralVocabulary.seed)
        #expect(d.counts[.model] == 1)
        #expect(d.counts[.folder] == 1)
        #expect(d.counts[.host] == 2)
    }
}
