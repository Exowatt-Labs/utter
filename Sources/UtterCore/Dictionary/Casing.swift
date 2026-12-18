// Not part of the phi remote port: Corrector runs it after the ported passes, so the port stays
// identical to the original (DictionaryParityTests).
//
// Puts a dictionary term's own capitalization back when the engine wrote the right word in the
// wrong case: "novadb" -> NovaDB, "/Deploy-App" -> /deploy-app. Only for terms whose spelling says
// the case matters (the same terms are also put back together when the engine split them with a
// hyphen or a dot: "nova-db" -> NovaDB):
//   - capitals inside the word or phrase (NovaDB, iMessage, Night Owl),
//   - all caps (AWS), unless the word is everyday English (a term "IT" never turns "it" into "IT"),
//   - slash commands,
//   - anything else that is not a common English word (Zorblex).
// A common word keeps the case it was heard in: a term "Comet" leaves "the comet" alone.

import Foundation

enum Casing {
    /// One term, split into the same chunks the corrector uses.
    struct Rule: Sendable {
        var chunks: [Correct.Chunk]
        /// The cores, lowercased, for matching.
        var keys: [String]
    }

    struct Table: Sendable {
        /// By the lowercased core of the first chunk; longer rules first.
        var rules: [String: [Rule]] = [:]
        /// One-word terms by their letters and digits only, for spellings the engine split with a
        /// hyphen or a dot ("nova-db" -> NovaDB), which the ported passes never look at.
        var joined: [String: String] = [:]
        var isEmpty: Bool { rules.isEmpty && joined.isEmpty }
    }

    static func table(_ terms: [DictionaryTerm]) -> Table {
        var table = Table()
        for t in terms where t.enabled && matters(t) {
            let spelling = t.kind == .command ? "/" + Corrector.commandName(t.canonical) : JSString.trim(t.canonical)
            let (head, chunks) = Correct.split(spelling)
            guard head.isEmpty, !chunks.isEmpty, chunks.allSatisfy({ !$0.core.isEmpty }) else { continue }
            let keys = chunks.map { $0.core.lowercased() }
            table.rules[keys[0], default: []].append(Rule(chunks: chunks, keys: keys))
            if t.kind == .word, chunks.count == 1, chunks[0].lead.isEmpty, chunks[0].trail.isEmpty,
               chunks[0].core.unicodeScalars.allSatisfy(JSString.isAlnum) {
                table.joined[Phonetic.normalizeWord(chunks[0].core)] = chunks[0].core
            }
        }
        for k in table.rules.keys { table.rules[k]!.sort { $0.chunks.count > $1.chunks.count } }
        return table
    }

    /// Whether a term's spelling says its case matters (see the top of the file).
    static func matters(_ term: DictionaryTerm) -> Bool {
        if term.kind == .command { return true }
        let spelling = JSString.trim(term.canonical)
        let letters = spelling.unicodeScalars.filter(JSString.isLetter)
        guard !letters.isEmpty else { return false }
        let words = JSString.splitOnSpace(spelling).filter { !$0.isEmpty }
        let upper = { (s: Unicode.Scalar) in (0x41...0x5A).contains(s.value) }
        if words.count == 1 && letters.count >= 2 && letters.allSatisfy(upper) {
            return !CommonWords.contains(spelling)
        }
        if letters.dropFirst().contains(where: upper) { return true }
        return !words.allSatisfy { w in
            let core = String(String.UnicodeScalarView(w.unicodeScalars.filter(JSString.isAlnum)))
            return core.isEmpty || CommonWords.contains(core)
        }
    }

    static func run(_ text: String, _ table: Table) -> (text: String, changes: [Correction]) {
        if table.isEmpty || JSString.trim(text).isEmpty { return (text, []) }
        var (head, chunks) = Correct.split(text)
        var changes: [Correction] = []
        var i = 0
        while i < chunks.count {
            guard let (rule, differs) = match(table, chunks, i) else {
                if let fixed = rejoin(table, chunks[i].core) {
                    changes.append(Correction(from: chunks[i].core, to: fixed, kind: .alias))
                    chunks[i].core = fixed
                }
                i += 1
                continue
            }
            let n = rule.chunks.count
            guard differs else {
                i += n
                continue
            }
            let from = (i..<(i + n)).map { k in chunks[k].core + (k < i + n - 1 ? chunks[k].space : "") }.joined()
            for k in 0..<n {
                let heard = chunks[i + k].core
                let suffix = k == n - 1 && heard.utf16.count > rule.chunks[k].core.utf16.count && JSString.hasPossessive(heard)
                    ? String(String.UnicodeScalarView(heard.unicodeScalars.suffix(2))) : ""
                chunks[i + k].core = rule.chunks[k].core + suffix
            }
            let to = (i..<(i + n)).map { k in chunks[k].core + (k < i + n - 1 ? chunks[k].space : "") }.joined()
            changes.append(Correction(from: from, to: to, kind: .casing))
            i += n
        }
        return (changes.isEmpty ? text : Correct.join(head, chunks), changes)
    }

    /// The longest rule that matches at chunk i ignoring case, and whether its case differs from what was heard.
    private static func match(_ table: Table, _ chunks: [Correct.Chunk], _ i: Int) -> (Rule, Bool)? {
        let first = chunks[i].core.lowercased()
        let candidates = (table.rules[first] ?? []) + (JSString.hasPossessive(first) ? table.rules[bare(first)] ?? [] : [])
        for rule in candidates {
            let n = rule.chunks.count
            guard i + n <= chunks.count else { continue }
            var ok = true
            var differs = false
            for k in 0..<n where ok {
                let heard = chunks[i + k], want = rule.chunks[k]
                var core = heard.core
                if k == n - 1, core.lowercased() != rule.keys[k], JSString.hasPossessive(core) { core = bare(core) }
                // The term's own punctuation must be there ("/" before a command), and words of a
                // phrase must follow each other with only a space between them.
                ok = core.lowercased() == rule.keys[k] && heard.lead.hasSuffix(want.lead) && heard.trail.hasPrefix(want.trail)
                    && (k == 0 || (chunks[i + k - 1].trail == rule.chunks[k - 1].trail && heard.lead == want.lead
                        && !chunks[i + k - 1].space.unicodeScalars.contains("\n")))
                if ok && !JSString.same(core, want.core) { differs = true }
            }
            if ok { return (rule, differs) }
        }
        return nil
    }

    /// "nova-db" -> "NovaDB", "Nova-DB's" -> "NovaDB's": a word split by hyphens, dots or underscores
    /// that is a dictionary term once joined. Nil for anything else.
    private static func rejoin(_ table: Table, _ core: String) -> String? {
        let word = bare(core)
        let parts = JSString.split(word) { "-_.\u{2010}\u{2011}".unicodeScalars.contains($0) }
        guard parts.count > 1, parts.allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy(JSString.isAlnum) }),
              let term = table.joined[Phonetic.normalizeWord(word)] else { return nil }
        return term + (word.utf16.count < core.utf16.count ? String(String.UnicodeScalarView(core.unicodeScalars.suffix(2))) : "")
    }

    private static func bare(_ s: String) -> String {
        JSString.hasPossessive(s) ? String(String.UnicodeScalarView(s.unicodeScalars.dropLast(2))) : s
    }
}
