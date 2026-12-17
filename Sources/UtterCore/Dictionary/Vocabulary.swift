// Ported from phi remote's dictionary (src/lib/dictionary/vocabulary.ts; Exowatt, Apache-2.0). Keep
// the two in step.
//
// The lookup tables the corrector uses, compiled from
//
//   - your own words, each with "heard as" spellings (source `user`);
//   - an optional built-in seed (source `seed`; Utter ships none, phi remote has its own);
//   - command and name lists (`Vocabulary.Source`): slash commands, model names, computer and
//     folder names. Utter's slash-command terms arrive here as one such list; the others exist so
//     the port stays 1:1 and the parity tests can run phi remote's own fixture.

import Foundation

enum Vocabulary {
    /// A word and how dictation mishears it.
    struct Word: Sendable, Equatable {
        var text: String
        var heardAs: [String] = []
    }

    enum CommandSource: String, Sendable, Codable { case builtin, `extension`, prompt, skill }

    struct Command: Sendable, Equatable, Codable {
        var name: String
        var source: CommandSource
    }

    /// What one source of names contributes (phi remote: one paired computer).
    struct Source: Sendable, Equatable {
        var name: String = ""
        var commands: [Command] = []
        var models: [String] = []
        var folders: [String] = []
    }

    /// Where a term came from, in order of precedence (lower wins).
    enum TermSource: Int, Sendable, Comparable, CaseIterable {
        case user, seed, model, command, host, folder
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    /// A single word the corrector can land on.
    struct Term: Sendable, Equatable {
        var text: String
        var norm: String
        var key: String
        var spelling: String
        var source: TermSource
    }

    /// "heard as" -> word, matched word for word (case and punctuation ignored).
    struct AliasRule: Sendable, Equatable {
        var tokens: [String]
        var text: String
        var user: Bool
    }

    /// One slash command the corrector can write after "slash ...".
    struct CommandTarget: Sendable, Equatable {
        var norm: String
        var key: String
        var spelling: String
        var output: String
        var words: Int
    }

    static let contextualStringsMax = 100

    /// Words of an alias or phrase, normalized ("Exa-Line" -> ["exaline"], "kicks remote" -> ["kicks", "remote"]).
    static func phraseTokens(_ phrase: String) -> [String] {
        JSString.splitOnSpace(phrase).map(Phonetic.normalizeWord).filter { !$0.isEmpty }
    }

    /// The parts of an identifier or name worth knowing as words: "jiv-mobile" -> ["jiv", "mobile"].
    static func nameParts(_ name: String) -> [String] {
        JSString.split(name) { JSString.isJSSpace($0) || "-_:./".unicodeScalars.contains($0) }
            .filter { $0.unicodeScalars.contains(where: JSString.isLetter) && Phonetic.normalizeWord($0).utf16.count >= 3 }
    }

    static let skillPrefix = "skill:"

    /// Slash targets: every command by its name, and skills also by their label unless another
    /// command has it. `extra` adds spoken forms ("heard as") for a command, after the names.
    static func commandTargets(_ commands: [Command], extra: [(spoken: String, output: String)] = []) -> [CommandTarget] {
        // A bare /<label> reaches a skill only when no other command has that name.
        let names = Set(commands.map(\.name))
        var out: [CommandTarget] = []
        var seen = Set<String>()
        func add(_ spoken: String, _ output: String) {
            let norm = Phonetic.normalizeWord(spoken)
            if norm.utf16.count < 2 || seen.contains(norm) { return }
            seen.insert(norm)
            let words = phraseTokens(String(String.UnicodeScalarView(spoken.unicodeScalars.map { "-_:".unicodeScalars.contains($0) ? " " : $0 }))).count
            out.append(CommandTarget(norm: norm, key: Phonetic.soundKey(norm), spelling: Phonetic.soundSpelling(norm), output: output, words: words))
        }
        // Names first: "/checkin" is the prompt template when one has that name, not the skill.
        for c in commands { add(c.name, c.name) }
        for c in commands where c.source == .skill && c.name.hasPrefix(skillPrefix) {
            let label = String(c.name.dropFirst(skillPrefix.count))
            add(label, names.contains(label) ? c.name : label)
        }
        for e in extra { add(e.spoken, e.output) }
        return out
    }

    /// Dedupe commands from every source by name (the first wins).
    static func mergeCommands(_ sources: [Source]) -> [Command] {
        var seen = Set<String>()
        var out: [Command] = []
        for s in sources { for c in s.commands where seen.insert(c.name).inserted { out.append(c) } }
        return out
    }

    static func label(_ command: String) -> String {
        command.hasPrefix(skillPrefix) ? String(command.dropFirst(skillPrefix.count)) : command
    }
}

/// The corrector's lookup tables (phi remote's `Dictionary`).
struct CompiledDictionary: Sendable {
    let aliases: [String: [Vocabulary.AliasRule]]
    let terms: [String: Vocabulary.Term]
    /// `terms` in insertion order (JS Map order decides ties between equally good matches).
    let termOrder: [String]
    let byKey: [String: [Vocabulary.Term]]
    /// Terms by their key with one sound removed (one-sound-off near misses: "Dubang" -> DubLang).
    let byKeyDeletion: [String: [Vocabulary.Term]]
    let commands: [Vocabulary.CommandTarget]
    /// Your words first, then the seed and the name lists, at most 100 (phi remote gives these to
    /// the speech engine as context; kept for parity).
    let contextualStrings: [String]
    /// How many words came from where.
    let counts: [Vocabulary.TermSource: Int]

    init(words: [Vocabulary.Word], sources: [Vocabulary.Source] = [], seed: [Vocabulary.Word] = [],
         commandAliases: [(spoken: String, output: String)] = []) {
        var terms: [String: Vocabulary.Term] = [:]
        var termOrder: [String] = []
        var aliases: [String: [Vocabulary.AliasRule]] = [:]
        var counts = Dictionary(uniqueKeysWithValues: Vocabulary.TermSource.allCases.map { ($0, 0) })

        func addTerm(_ text: String, _ source: Vocabulary.TermSource) {
            let t = JSString.trim(text)
            let norm = Phonetic.normalizeWord(t)
            if norm.isEmpty || JSString.containsSpace(t) { return } // multi-word texts are reached through their aliases only
            if let prev = terms[norm] {
                if prev.source <= source { return }
            } else {
                termOrder.append(norm)
            }
            terms[norm] = Vocabulary.Term(text: t, norm: norm, key: Phonetic.soundKey(norm), spelling: Phonetic.soundSpelling(norm), source: source)
        }
        func addAlias(_ heard: String, _ text: String, user: Bool) {
            let tokens = Vocabulary.phraseTokens(heard)
            if tokens.isEmpty || Vocabulary.phraseTokens(text) == tokens { return }
            let list = aliases[tokens[0]] ?? []
            // Your own spelling of a phrase wins over the built-in one.
            if list.contains(where: { $0.tokens == tokens && ($0.user || !user) }) { return }
            var kept = list.filter { $0.tokens != tokens }
            kept.append(Vocabulary.AliasRule(tokens: tokens, text: JSString.trim(text), user: user))
            // Stable: longer phrases first, then yours.
            kept = kept.enumerated().sorted { a, b in
                if a.element.tokens.count != b.element.tokens.count { return a.element.tokens.count > b.element.tokens.count }
                if a.element.user != b.element.user { return a.element.user }
                return a.offset < b.offset
            }.map(\.element)
            aliases[tokens[0]] = kept
        }

        var strings: [String] = []
        var stringSeen = Set<String>()
        func addString(_ s: String) {
            let t = JSString.trim(s)
            let k = t.lowercased()
            if t.isEmpty || JSString.jsLength(t) > 60 || stringSeen.contains(k) { return }
            stringSeen.insert(k)
            strings.append(t)
        }

        for w in words {
            addTerm(w.text, .user)
            for h in w.heardAs { addAlias(h, w.text, user: true) }
            addString(w.text)
            counts[.user, default: 0] += 1
        }
        // A command's heard-as phrases: "slash <phrase>" (commandTargets) and the phrase itself
        // become the command; never a word to match by sound.
        for a in commandAliases { addAlias(a.spoken, "/" + a.output, user: true) }
        for s in seed {
            addTerm(s.text, .seed)
            for h in s.heardAs { addAlias(h, s.text, user: false) }
            addString(s.text)
            counts[.seed, default: 0] += 1
        }

        var modelNames: [String] = []
        for s in sources { for m in s.models where !modelNames.contains(m) { modelNames.append(m) } }
        for name in modelNames {
            for p in Vocabulary.nameParts(name) where !CommonWords.contains(p) { addTerm(p, .model) }
        }
        let commands = Vocabulary.mergeCommands(sources)
        for c in commands {
            for p in Vocabulary.nameParts(Vocabulary.label(c.name)) where !CommonWords.contains(p) { addTerm(p, .command) }
        }
        var hostNames: [String] = []
        for s in sources where !s.name.isEmpty && !hostNames.contains(s.name) { hostNames.append(s.name) }
        for name in hostNames { for p in Vocabulary.nameParts(name) where !CommonWords.contains(p) { addTerm(p, .host) } }
        var folders: [String] = []
        for s in sources { for f in s.folders where !folders.contains(f) { folders.append(f) } }
        for f in folders { for p in Vocabulary.nameParts(f) where !CommonWords.contains(p) { addTerm(p, .folder) } }

        counts[.model] = modelNames.count
        counts[.command] = commands.count
        counts[.host] = hostNames.count
        counts[.folder] = folders.count

        for m in modelNames { addString(m) }
        for c in commands { addString(Vocabulary.label(c.name)) }
        for n in hostNames { addString(n) }
        for f in folders { addString(f) }

        var byKey: [String: [Vocabulary.Term]] = [:]
        var byKeyDeletion: [String: [Vocabulary.Term]] = [:]
        for norm in termOrder {
            let t = terms[norm]!
            if t.key.isEmpty { continue }
            byKey[t.key, default: []].append(t)
            if t.key.utf8.count >= 5 {
                var seenDeletion = Set<String>()
                for d in Phonetic.keyDeletions(t.key) where seenDeletion.insert(d).inserted { byKeyDeletion[d, default: []].append(t) }
            }
        }

        self.aliases = aliases
        self.terms = terms
        self.termOrder = termOrder
        self.byKey = byKey
        self.byKeyDeletion = byKeyDeletion
        self.commands = Vocabulary.commandTargets(commands, extra: commandAliases)
        self.contextualStrings = Array(strings.prefix(Vocabulary.contextualStringsMax))
        self.counts = counts
    }
}
