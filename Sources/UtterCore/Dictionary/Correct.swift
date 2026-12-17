// Ported from phi remote's dictionary (src/lib/dictionary/correct.ts; Exowatt, Apache-2.0). Keep the
// two in step: Tests/UtterCoreTests/DictionaryParityTests.swift checks it against the original.
//
// Dictionary-based correction of what dictation heard. Three passes, all conservative:
//
//   1. Slash commands: "slash X", "forward slash X" (also heard as "for slash", "for sash") and
//      "/X" become `/<command>` when X sounds like one of your commands:
//      "forward slash deploy app" -> "/deploy-app", "slash run tests" -> "/run-tests".
//      Anything else after "slash" stays as heard.
//   2. "heard as" spellings: "exa lean" -> Exaline.
//   3. Near misses by sound: one to three words that sound like one of your words ("XLine",
//      "arcodine", "X A tree") become it. A common English word is never changed this way, and a
//      run of words is joined only from one that is not.
//
// Case and punctuation around a corrected word are kept; text is never added or removed
// otherwise. Pure functions only.

import Foundation

enum Correct {
    enum Kind: String, Sendable { case command, alias, word }

    struct Change: Sendable, Equatable {
        var from: String
        var to: String
        var kind: Kind
    }

    /// The corrected text and every change made. `bySound` off (sound matching assumes English
    /// spelling) keeps commands and "heard as" spellings only.
    static func run(_ text: String, _ dict: CompiledDictionary, bySound: Bool = true) -> (text: String, changes: [Change]) {
        if JSString.trim(text).isEmpty { return (text, []) }
        var changes: [Change] = []
        let (head, chunks) = split(text)
        let next = wordPass(dict, slashPass(dict, chunks, &changes), &changes, bySound: bySound)
        return (changes.isEmpty ? text : join(head, next), changes)
    }

    // MARK: - Chunks

    /// One whitespace-separated piece of the text: punctuation before, the word, punctuation after.
    struct Chunk: Equatable {
        var lead: String
        var core: String
        var trail: String
        var space: String
        var command = false
    }

    private static let numbers: [String: String] = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6", "seven": "7",
        "eight": "8", "nine": "9", "ten": "10",
    ]
    private static let slashLead: Set<String> = ["forward", "for", "four"]
    /// Words after "slash" looked at for a command name.
    private static let commandWordsMax = 5

    static func split(_ text: String) -> (head: String, chunks: [Chunk]) {
        // JS text.split(/(\s+)/): words at even indexes, the spaces after them at odd ones.
        var parts: [String] = []
        var cur = String.UnicodeScalarView()
        var inSpace = false
        for s in text.unicodeScalars {
            let space = JSString.isJSSpace(s)
            if space != inSpace {
                parts.append(String(cur))
                cur = .init()
                inSpace = space
            }
            cur.append(s)
        }
        parts.append(String(cur))
        if inSpace { parts.append("") }

        var head = ""
        var i = 0
        if parts[0].isEmpty {
            head = parts.count > 1 ? parts[1] : ""
            i = 2
        }
        var chunks: [Chunk] = []
        while i < parts.count {
            defer { i += 2 }
            let raw = Array(parts[i].unicodeScalars)
            let space = i + 1 < parts.count ? parts[i + 1] : ""
            if raw.isEmpty {
                if chunks.isEmpty { head += space } else { chunks[chunks.count - 1].space += space }
                continue
            }
            let leadEnd = raw.firstIndex(where: JSString.isAlnum) ?? raw.count
            var coreEnd = raw.count
            while coreEnd > leadEnd && !JSString.isAlnum(raw[coreEnd - 1]) && !JSString.isApostrophe(raw[coreEnd - 1]) { coreEnd -= 1 }
            let lead = string(raw[..<leadEnd])
            let core = Array(raw[leadEnd..<coreEnd])
            let trail = string(raw[coreEnd...])
            // "everything/run": a slash glued to the word before it may start a command ("/run - tests").
            if let slash = core.firstIndex(of: "/"), slash > 0, slash + 1 < core.count,
               core[..<slash].allSatisfy(JSString.isLetter), JSString.isLetter(core[slash + 1]),
               core[(slash + 1)...].allSatisfy(JSString.isAlnum) {
                chunks.append(Chunk(lead: lead, core: string(core[..<slash]), trail: "", space: ""))
                chunks.append(Chunk(lead: "/", core: string(core[(slash + 1)...]), trail: trail, space: space))
                continue
            }
            chunks.append(Chunk(lead: lead, core: string(core), trail: trail, space: space))
        }
        return (head, chunks)
    }

    private static func string<S: Sequence>(_ scalars: S) -> String where S.Element == Unicode.Scalar {
        var v = String.UnicodeScalarView()
        v.append(contentsOf: scalars)
        return String(v)
    }

    static func join(_ head: String, _ chunks: [Chunk]) -> String {
        head + chunks.map { $0.lead + $0.core + $0.trail + $0.space }.joined()
    }

    private static func bare(_ core: String) -> String {
        JSString.hasPossessive(core) ? string(core.unicodeScalars.dropLast(2)) : core
    }

    private static func possessive(_ core: String) -> String {
        JSString.hasPossessive(core) ? string(core.unicodeScalars.suffix(2)) : ""
    }

    /// Nothing between chunk i and chunk i+1 but a space (no comma, no quote, no line break).
    private static func joined(_ chunks: [Chunk], _ i: Int) -> Bool {
        guard i >= 0, i + 1 < chunks.count else { return false }
        let a = chunks[i], b = chunks[i + 1]
        return a.trail.isEmpty && b.lead.isEmpty && !a.space.unicodeScalars.contains("\n") && !JSString.hasPossessive(a.core)
    }

    /// Letters/digits, optionally a possessive: /^[A-Za-z0-9]+(['’]s)?$/.
    private static func isSimple(_ core: String) -> Bool {
        var v = Array(core.unicodeScalars)
        if v.count >= 3 && JSString.isApostrophe(v[v.count - 2]) && v[v.count - 1] == "s" { v.removeLast(2) }
        return !v.isEmpty && v.allSatisfy(JSString.isAlnum)
    }

    /// A word worth correcting: letters/digits only (no "site-agent", "5.5", "/new").
    private static func isWord(_ c: Chunk) -> Bool { !c.command && isSimple(c.core) }

    /// all lowercase, ALL CAPS or Capitalized (not "OpalStar" or "iMessage").
    private static func plainCase(_ word: String) -> Bool {
        let rest = string(word.unicodeScalars.dropFirst())
        return JSString.same(word, word.lowercased()) || JSString.same(word, word.uppercased()) || JSString.same(rest, rest.lowercased())
    }

    private static func isSingleLetter(_ core: String) -> Bool {
        let v = core.unicodeScalars
        return v.count == 1 && JSString.isLetter(v.first!)
    }

    /// Common English (never corrected by sound). Single letters other than "a" and "I" are not.
    private static func isCommon(_ core: String) -> Bool {
        let b = bare(core)
        if !b.isEmpty && b.unicodeScalars.allSatisfy(JSString.isDigit) { return true }
        if isSingleLetter(b) { return ["a", "A", "i", "I"].contains(b) }
        return CommonWords.contains(b)
    }

    private static func isDashes(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy { $0 == "-" || $0 == "\u{2013}" || $0 == "\u{2014}" }
    }

    // MARK: - 1. Slash commands

    private struct Marker {
        var start: Int
        var first: Int
        var firstCore: String?
    }

    /// "slash" / "forward slash" / "for sash" / "/" / "/word" at chunk i.
    private static func slashMarker(_ chunks: [Chunk], _ i: Int) -> Marker? {
        let c = chunks[i]
        let n = Phonetic.normalizeWord(c.core)
        let before = i > 0 && joined(chunks, i - 1) && slashLead.contains(Phonetic.normalizeWord(chunks[i - 1].core)) ? i - 1 : i
        if c.lead.isEmpty && isWord(c) && n == "slash" { return Marker(start: before, first: i + 1, firstCore: nil) }
        if c.lead.isEmpty && isWord(c) && n == "sash" && before == i - 1 && Phonetic.normalizeWord(chunks[i - 1].core) != "four" {
            return Marker(start: before, first: i + 1, firstCore: nil)
        }
        let lead = Array(c.lead.unicodeScalars)
        if lead.last == "/" && !lead.dropLast().contains("/") {
            // "/" alone, or "/word" (some engines write the slash themselves: "/run - tests"); a
            // "forward" before it is part of it. ("for /x" stays: the engine heard "for" as a word then.)
            let start = c.lead == "/" && i > 0 && chunks[i - 1].trail.isEmpty && Phonetic.normalizeWord(chunks[i - 1].core) == "forward" ? i - 1 : i
            if c.core.isEmpty { return Marker(start: start, first: i + 1, firstCore: nil) }
            if isWord(c) { return Marker(start: start, first: i, firstCore: c.core) }
        }
        return nil
    }

    private struct CommandMatch {
        var output: String
        var last: Int
        var score: Double
    }

    private static func matchCommand(_ dict: CompiledDictionary, _ chunks: [Chunk], _ m: Marker) -> CommandMatch? {
        // The words after the marker, skipping dashes; stop at punctuation.
        var words: [(index: Int, norm: String)] = []
        var j = m.first
        while j < chunks.count && words.count < commandWordsMax {
            defer { j += 1 }
            let c = chunks[j]
            if j == m.first, m.firstCore != nil {
                words.append((j, Phonetic.normalizeWord(c.core)))
            } else if c.core.isEmpty && isDashes(c.lead + c.trail) {
                continue
            } else if isWord(c) && (c.lead.isEmpty || j == m.first) {
                if j > m.first, let prev = words.last {
                    let t = chunks[prev.index].trail
                    if !t.isEmpty && !isDashes(t) { break }
                }
                words.append((j, Phonetic.normalizeWord(bare(c.core))))
            } else {
                break
            }
            if !c.trail.isEmpty && !isDashes(c.trail) { break }
        }
        var best: CommandMatch?
        var spoken = ""
        for (k, word) in words.enumerated() {
            spoken += k > 0 ? (numbers[word.norm] ?? word.norm) : word.norm
            let key = Phonetic.soundKey(spoken)
            for t in dict.commands {
                if k + 1 > t.words + 1 { continue }
                var score = 0.0
                if spoken == t.norm {
                    score = 1
                } else if key == t.key {
                    score = Phonetic.soundSimilarity(spoken, t.norm)
                } else if t.key.utf8.count >= 5 && Phonetic.editDistance(key, t.key) == 1 {
                    let sim = Phonetic.soundSimilarity(spoken, t.norm)
                    score = sim >= 0.8 ? sim * 0.95 : 0
                }
                if score < 0.6 { continue }
                // Better match first; then the longer name ("deploy app" is /deploy-app, not /deploy + "app").
                if best == nil || score > best!.score + 1e-9 || (abs(score - best!.score) < 1e-9 && word.index > best!.last) {
                    best = CommandMatch(output: t.output, last: word.index, score: score)
                }
            }
        }
        return best
    }

    private static func slashPass(_ dict: CompiledDictionary, _ chunks: [Chunk], _ out: inout [Change]) -> [Chunk] {
        if dict.commands.isEmpty { return chunks }
        var result: [Chunk] = []
        var i = 0
        while i < chunks.count {
            defer { i += 1 }
            guard let m = slashMarker(chunks, i), let match = matchCommand(dict, chunks, m) else {
                result.append(chunks[i])
                continue
            }
            // The marker may have started at the previous chunk ("forward slash"): take it back.
            if m.start < i { result.removeLast() }
            // A command starts after a space ("everything/run - tests" -> "everything /run-tests").
            if let before = result.last, before.space.isEmpty { result[result.count - 1].space = " " }
            let first = chunks[m.start]
            let last = chunks[match.last]
            let lead = m.start == i && chunks[i].lead.unicodeScalars.last == "/" ? string(chunks[i].lead.unicodeScalars.dropLast()) : first.lead
            let span = chunks[m.start...match.last]
            let from = span.enumerated().map { k, c in c.lead + c.core + c.trail + (k < span.count - 1 ? c.space : "") }.joined()
            let replacement = Chunk(lead: lead + "/", core: match.output, trail: last.trail, space: last.space, command: true)
            if !JSString.same(JSString.trim(from), lead + "/" + match.output + last.trail) {
                out.append(Change(from: JSString.trim(from), to: "/" + match.output, kind: .command))
            }
            result.append(replacement)
            i = match.last
        }
        return result
    }

    // MARK: - 2 + 3. "heard as" spellings and near misses

    private struct SpanMatch {
        var length: Int
        var text: String
        var kind: Kind
        var score: Double
    }

    private static func matchAlias(_ dict: CompiledDictionary, _ chunks: [Chunk], _ i: Int) -> SpanMatch? {
        if chunks[i].command { return nil }
        let first = Phonetic.normalizeWord(chunks[i].core)
        let firstBare = Phonetic.normalizeWord(bare(chunks[i].core))
        let rules = (dict.aliases[first] ?? []) + (first != firstBare ? (dict.aliases[firstBare] ?? []) : [])
        for rule in rules {
            let n = rule.tokens.count
            var ok = true
            var k = 0
            while k < n && ok {
                defer { k += 1 }
                guard i + k < chunks.count, !chunks[i + k].command, k == 0 || joined(chunks, i + k - 1) else {
                    ok = false
                    continue
                }
                let c = chunks[i + k]
                // Only the last word may carry a possessive ("exalean's").
                ok = Phonetic.normalizeWord(c.core) == rule.tokens[k] || (k == n - 1 && Phonetic.normalizeWord(bare(c.core)) == rule.tokens[k])
            }
            if ok { return SpanMatch(length: n, text: rule.text, kind: .alias, score: 2) }
        }
        return nil
    }

    /// Joined words must begin like the word they become ("XA Tree" -> ExaTree; not "gh Exaline", whose "gh" is silent).
    private static func startsAlike(_ first: String, _ norm: String) -> Bool {
        let a = Phonetic.soundSpelling(first)
        return !a.isEmpty && a.utf8.first == Phonetic.soundSpelling(norm).utf8.first
    }

    private static func isCurated(_ t: Vocabulary.Term) -> Bool { t.source == .user || t.source == .seed || t.source == .model }

    /// How close a single heard word must sound to a dictionary word. Dictation mishears a name as
    /// a word that sounds almost the same, so the bar is high, and higher for short words: three
    /// letters or fewer must sound identical ("kix" -> qix).
    private static func closeEnough(_ heard: String, _ sim: Double, _ sameKey: Bool) -> Bool {
        let n = heard.utf16.count
        if n <= 3 { return sameKey && sim == 1 }
        let bar = n == 4 ? 0.85 : 0.75
        return sameKey ? sim >= bar : sim >= max(bar, 0.8)
    }

    /// /^[A-Z0-9]{2,3}$/: short all-caps acronyms (AWS, SSO).
    private static func isShortAcronym(_ s: String) -> Bool {
        let v = s.unicodeScalars
        return (2...3).contains(v.count) && v.allSatisfy { JSString.isDigit($0) || (0x41...0x5A).contains($0.value) }
    }

    private static func matchWords(_ dict: CompiledDictionary, _ chunks: [Chunk], _ i: Int) -> SpanMatch? {
        if !isWord(chunks[i]) { return nil }
        // Spelled-out letters ("J E V", "X O tree") may run longer than three words.
        var maxLen = 3
        var letters = 0
        if isSingleLetter(chunks[i].core) {
            letters = 1
            while letters < 8 && joined(chunks, i + letters - 1) && isWord(chunks[i + letters]) && isSingleLetter(chunks[i + letters].core) { letters += 1 }
            maxLen = max(maxLen, min(8, letters + 1))
        }
        // Only your "heard as" spellings change a common word, and words are joined only from one
        // that is not ("X A tree", "QV four"; never "be XALine").
        if isCommon(chunks[i].core) { return nil }
        var best: SpanMatch?
        var spoken = ""
        for k in 0..<maxLen {
            guard i + k < chunks.count else { break }
            let c = chunks[i + k]
            if !isWord(c) || (k > 0 && !joined(chunks, i + k - 1)) { break }
            let w = Phonetic.normalizeWord(bare(c.core))
            spoken += k > 0 ? (numbers[w] ?? w) : w
            let span = k + 1
            let multi = span > 1
            let heard = bare(c.core)
            // An exact dictionary word (or its plural) ends the search: it is either right already or
            // only needs its spelling ("MINIDB" -> MiniDB). Its case changes only towards a word the
            // dictionary knows properly that has capitals of its own, and only when what was heard is
            // plainly cased: "OpalStar" was cased on purpose, "Labbox" starts a sentence, and a folder
            // or command name never lowercases what was heard.
            var plural: Vocabulary.Term?
            if !multi && spoken.hasSuffix("s") {
                let stem = spoken.hasSuffix("es") ? String(spoken.dropLast(2)) : String(spoken.dropLast())
                if let singular = dict.terms[stem] ?? dict.terms[String(spoken.dropLast())], !singular.norm.hasSuffix("s") {
                    plural = singular // "Postgress" is no plural
                }
            }
            let direct = dict.terms[spoken]
            if let exact = direct ?? plural, !multi || exact.source == .user || exact.source == .seed {
                let text = exact.text + (direct == nil ? String(spoken.dropFirst(exact.norm.count)) : "")
                if !multi {
                    let respell = isCurated(exact) && !JSString.same(exact.text, exact.text.lowercased()) && plainCase(heard) && !JSString.same(text, heard)
                    return respell ? SpanMatch(length: 1, text: text, kind: .word, score: 2) : nil
                }
                if best == nil || best!.score < 2 { best = SpanMatch(length: span, text: text, kind: .word, score: 2) }
                continue
            }
            // Spelled-out letters only ever match exactly; so do short all-caps acronyms and anything
            // with digits in it ("railgate0").
            if k < letters || (!multi && isShortAcronym(heard)) || (!multi && spoken.unicodeScalars.contains(where: JSString.isDigit)) || spoken.utf8.count < 2 { continue }
            let key = Phonetic.soundKey(spoken)
            var seen = Set<String>()
            func consider(_ t: Vocabulary.Term, _ sameKey: Bool) {
                if !seen.insert(t.norm).inserted { return }
                // Near misses land only on words the dictionary knows properly (yours, the built-in
                // ones and model names); joined words only on yours and the built-in ones, sounding the same.
                if !isCurated(t) || (multi && (!sameKey || t.source == .model || !startsAlike(chunks[i].core, t.norm))) { return }
                let sim = Phonetic.soundSimilarity(spoken, t.norm)
                if multi ? sim < 0.9 : !closeEnough(spoken, sim, sameKey) { return }
                let score = sameKey ? sim : sim * 0.95
                if best == nil || score > best!.score { best = SpanMatch(length: span, text: t.text, kind: .word, score: score) }
            }
            for t in dict.byKey[key] ?? [] { consider(t, true) }
            if !multi && key.utf8.count >= 4 {
                for t in dict.byKeyDeletion[key] ?? [] { consider(t, false) } // one sound missing from what was heard
                for d in Phonetic.keyDeletions(key) {
                    for t in dict.byKey[d] ?? [] where Phonetic.editDistance(key, t.key) == 1 { consider(t, false) } // one extra sound
                    for t in dict.byKeyDeletion[d] ?? [] where Phonetic.editDistance(key, t.key) == 1 { consider(t, false) } // one sound swapped
                }
            }
        }
        return best
    }

    private static func wordPass(_ dict: CompiledDictionary, _ chunks: [Chunk], _ out: inout [Change], bySound: Bool) -> [Chunk] {
        var result: [Chunk] = []
        var i = 0
        while i < chunks.count {
            guard let m = matchAlias(dict, chunks, i) ?? (bySound ? matchWords(dict, chunks, i) : nil) else {
                result.append(chunks[i])
                i += 1
                continue
            }
            let first = chunks[i]
            let last = chunks[i + m.length - 1]
            let span = chunks[i..<(i + m.length)]
            let fromCore = span.enumerated().map { k, c in c.core + (k < span.count - 1 ? c.space : "") }.joined()
            let core = m.text + possessive(last.core)
            if !JSString.same(core, fromCore) { out.append(Change(from: fromCore, to: core, kind: m.kind)) }
            result.append(Chunk(lead: first.lead, core: core, trail: last.trail, space: last.space))
            i += m.length
        }
        return result
    }
}
