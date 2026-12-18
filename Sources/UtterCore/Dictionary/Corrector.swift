import Foundation

/// Fixes what the engine heard using the dictionary: spoken slash commands ("slash deploy app" ->
/// `/deploy-app`, only for known commands), "heard as" spellings, and conservative near misses by
/// sound that never touch common English words. A port of phi remote's corrector (Correct.swift).
///
/// How `DictionaryTerm`s map onto it:
/// - a `.word` term is one of "your words": its canonical spelling plus its heard-as phrases;
/// - a `.command` term (`/name`, `skill:name` allowed) is a slash command target. Its heard-as
///   phrases are extra spoken forms after "slash" and, like any heard-as, are replaced wherever
///   they are heard word for word. Commands are never matched by sound outside "slash ...".
public final class Corrector: Sendable {
    let dictionary: CompiledDictionary
    let phonetic: Bool
    /// The last step, after the ported passes: a term's own capitalization (Casing.swift).
    let casing: Casing.Table

    /// `phonetic` off keeps commands and heard-as spellings only (config `dictionary.phonetic`).
    public convenience init(terms: [DictionaryTerm], phonetic: Bool = true) {
        var words: [Vocabulary.Word] = []
        var commands: [Vocabulary.Command] = []
        var commandAliases: [(spoken: String, output: String)] = []
        // A stable order, whatever order the store returns: it decides ties between equally good matches.
        let enabled = terms.filter(\.enabled).sorted {
            let a = $0.canonical.lowercased(), b = $1.canonical.lowercased()
            return a != b ? a < b : $0.canonical < $1.canonical
        }
        for t in enabled {
            switch t.kind {
            case .word:
                words.append(Vocabulary.Word(text: t.canonical, heardAs: t.heardAs))
            case .command:
                let name = Corrector.commandName(t.canonical)
                guard !name.isEmpty else { continue }
                commands.append(Vocabulary.Command(name: name, source: name.hasPrefix(Vocabulary.skillPrefix) ? .skill : .prompt))
                for h in t.heardAs { commandAliases.append((h, name)) }
            }
        }
        self.init(dictionary: CompiledDictionary(words: words, sources: [Vocabulary.Source(commands: commands)], commandAliases: commandAliases),
                  phonetic: phonetic, casing: Casing.table(enabled))
    }

    init(dictionary: CompiledDictionary, phonetic: Bool = true, casing: Casing.Table = Casing.Table()) {
        self.dictionary = dictionary
        self.phonetic = phonetic
        self.casing = casing
    }

    public func correct(_ text: String) -> (text: String, corrections: [Correction]) {
        let r = Correct.run(text, dictionary, bySound: phonetic)
        let cased = Casing.run(r.text, casing)
        return (cased.text, r.changes.map { Correction(from: $0.from, to: $0.to, kind: Corrector.kind($0.kind)) } + cased.changes)
    }

    /// "/run-tests", " run-tests " -> "run-tests".
    static func commandName(_ canonical: String) -> String {
        var s = JSString.trim(canonical)
        while s.hasPrefix("/") { s.removeFirst() }
        return s
    }

    private static func kind(_ k: Correct.Kind) -> Correction.Kind {
        switch k {
        case .command: .command
        case .alias: .alias
        case .word: .phonetic
        }
    }
}
