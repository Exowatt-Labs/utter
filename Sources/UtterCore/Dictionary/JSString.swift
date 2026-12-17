// Small string helpers that behave like the JavaScript the corrector was ported from: they work
// on Unicode scalars (Swift's Characters merge "\r\n" and compare canonically, JS does neither)
// and use JS's definition of whitespace (`\s`).

import Foundation

enum JSString {
    static func isJSSpace(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: true
        default: false
        }
    }

    static func isAlnum(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: true
        default: false
        }
    }

    static func isLetter(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x41...0x5A, 0x61...0x7A: true
        default: false
        }
    }

    static func isDigit(_ s: Unicode.Scalar) -> Bool { (0x30...0x39).contains(s.value) }

    static func isLowerAlnum(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x30...0x39, 0x61...0x7A: true
        default: false
        }
    }

    static func isApostrophe(_ s: Unicode.Scalar) -> Bool { s == "'" || s == "\u{2019}" }

    /// JS `s.trim()`.
    static func trim(_ s: String) -> String {
        let v = s.unicodeScalars
        guard let start = v.firstIndex(where: { !isJSSpace($0) }) else { return "" }
        let end = v.lastIndex(where: { !isJSSpace($0) })!
        return String(v[start...end])
    }

    static func containsSpace(_ s: String) -> Bool { s.unicodeScalars.contains(where: isJSSpace) }

    /// JS `s.split(/\s+/)`, keeping the empty first/last pieces JS keeps.
    static func splitOnSpace(_ s: String) -> [String] {
        split(s, where: isJSSpace)
    }

    /// JS `s.split(/[<class>]+/)` for a one-scalar predicate.
    static func split(_ s: String, where isSeparator: (Unicode.Scalar) -> Bool) -> [String] {
        var parts: [String] = []
        var cur = String.UnicodeScalarView()
        var inSep = false
        for c in s.unicodeScalars {
            if isSeparator(c) {
                if !inSep { parts.append(String(cur)); cur = .init(); inSep = true }
            } else {
                inSep = false
                cur.append(c)
            }
        }
        parts.append(String(cur))
        return parts
    }

    /// Exact (scalar by scalar) equality, as JS `===` on strings.
    static func same(_ a: String, _ b: String) -> Bool { a.unicodeScalars.elementsEqual(b.unicodeScalars) }

    /// "word's" / "word’s".
    static func hasPossessive(_ s: String) -> Bool {
        let v = Array(s.unicodeScalars.suffix(2))
        return v.count == 2 && isApostrophe(v[0]) && v[1] == "s"
    }

    /// Length in UTF-16 code units (JS `length`).
    static func jsLength(_ s: String) -> Int { s.utf16.count }
}
