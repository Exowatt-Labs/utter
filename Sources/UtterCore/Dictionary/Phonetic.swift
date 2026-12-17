// Ported from phi remote's dictionary (src/lib/dictionary/phonetic.ts; Exowatt, Apache-2.0). Keep the
// two in step.
//
// How a word sounds, coarsely, for matching what dictation heard against the dictionary:
//
//   soundSpelling  the word respelled the way it is said: ph -> f, ch/sh -> j, c -> k or s, z -> s,
//                  x -> ks (a leading X is "ex": "XLine" -> "eksline"), double letters once.
//                  "Chiv" and "Jiv" both become "jiv"; "fi" and "phi" both "fi".
//   soundKey       its consonant skeleton: soundSpelling with voiced and voiceless pairs merged
//                  (b/p, d/t, g/k, v/f) and vowels dropped (a leading vowel kept as "a").
//                  "postgrass" and "Postgres" are both "pstkrs".
//
// Two words are near misses when their keys are equal and their sound spellings are close
// (`soundSimilarity`, 1 - edit distance / length).

import Foundation

enum Phonetic {
    /// Lowercase ASCII letters and digits only.
    static func normalizeWord(_ word: String) -> String {
        var out = String.UnicodeScalarView()
        for s in word.lowercased().unicodeScalars where JSString.isLowerAlnum(s) { out.append(s) }
        return String(out)
    }

    static func soundSpelling(_ word: String) -> String {
        String(decoding: spelling(Array(normalizeWord(word).utf8)), as: UTF8.self)
    }

    static func soundKey(_ word: String) -> String {
        String(decoding: key(fromSpelling: spelling(Array(normalizeWord(word).utf8))), as: UTF8.self)
    }

    /// Levenshtein distance (small ASCII strings).
    static func editDistance(_ a: String, _ b: String) -> Int {
        editDistance(Array(a.utf8), Array(b.utf8))
    }

    /// 1 for the same sound spelling, 0 for nothing in common.
    static func soundSimilarity(_ a: String, _ b: String) -> Double {
        let x = spelling(Array(normalizeWord(a).utf8))
        let y = spelling(Array(normalizeWord(b).utf8))
        let n = max(x.count, y.count)
        return n == 0 ? 0 : 1 - Double(editDistance(x, y)) / Double(n)
    }

    /// Every string `key` becomes with one character removed (for one-edit key lookups).
    static func keyDeletions(_ key: String) -> [String] {
        let b = Array(key.utf8)
        return b.indices.map { i in String(decoding: b[..<i] + b[(i + 1)...], as: UTF8.self) }
    }

    // MARK: - On normalized bytes (a-z, 0-9)

    private static let vowels: Set<UInt8> = Set("aeiouy".utf8)
    private static let voicing: [UInt8: UInt8] = [b("b"): b("p"), b("d"): b("t"), b("g"): b("k"), b("v"): b("f")]

    private static func b(_ s: Unicode.Scalar) -> UInt8 { UInt8(s.value) }

    static func spelling(_ input: [UInt8]) -> [UInt8] {
        var w = input
        if w.isEmpty { return w }
        if w[0] == b("x") { w = Array("eks".utf8) + w.dropFirst() }
        // ^(kn|gn|pn|wr|ps) -> its second letter
        if w.count >= 2, ["kn", "gn", "pn", "wr", "ps"].contains(where: { Array($0.utf8) == Array(w[0..<2]) }) {
            w.removeFirst()
        }
        w = replace(w, ["ph"], "f")
        w = replace(w, ["gh"], "")
        w = replace(w, ["tch", "dg"], "j")
        w = replace(w, ["sch"], "sk")
        w = replace(w, ["ch", "sh"], "j")
        w = replace(w, ["ck"], "k")
        w = replace(w, ["qu"], "kw")
        w = replace(w, ["q"], "k")
        w = replace(w, ["x"], "ks")
        w = replace(w, ["c"], "s", before: "eiy")
        w = replace(w, ["c"], "k")
        w = replace(w, ["g"], "j", before: "eiy")
        w = replace(w, ["z"], "s")
        var out: [UInt8] = []
        for ch in w where ch != out.last { out.append(ch) }
        return out
    }

    static func key(fromSpelling w: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        for i in w.indices {
            let ch = w[i]
            let k: UInt8
            if vowels.contains(ch) {
                if i > 0 { continue }
                k = b("a")
            } else if ch == b("h") {
                continue
            } else if ch == b("w") {
                // w only where it is heard: before a vowel ("watt"), not in "ow"/"aw".
                guard i + 1 < w.count, vowels.contains(w[i + 1]) else { continue }
                k = ch
            } else {
                k = voicing[ch] ?? ch
            }
            if k != out.last { out.append(k) }
        }
        return out
    }

    static func editDistance(_ a: [UInt8], _ b: [UInt8]) -> Int {
        if a == b { return 0 }
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = prev
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    /// JS `s.replace(/alt1|alt2(?=[before])/g, rep)`: left to right, alternatives in order, no overlap.
    private static func replace(_ s: [UInt8], _ alternatives: [String], _ rep: String, before: String? = nil) -> [UInt8] {
        let alts = alternatives.map { Array($0.utf8) }
        let r = Array(rep.utf8)
        let next = before.map { Set($0.utf8) }
        var out: [UInt8] = []
        out.reserveCapacity(s.count + 4)
        var i = 0
        scan: while i < s.count {
            for a in alts where i + a.count <= s.count && Array(s[i..<(i + a.count)]) == a {
                if let next, !(i + a.count < s.count && next.contains(s[i + a.count])) { continue }
                out += r
                i += a.count
                continue scan
            }
            out.append(s[i])
            i += 1
        }
        return out
    }
}
