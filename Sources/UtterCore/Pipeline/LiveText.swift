import Foundation

/// Word handling for live dictation: comparing passes, joining committed pieces, typing them.
/// Pure, so it is tested without audio.
public enum LiveText {
    /// A word reduced to what two passes must agree on: lower case, letters and digits only. A
    /// pass that ends mid-sentence often puts a period after its last word, and the next pass
    /// drops it, so punctuation and case are not part of agreement.
    public static func key(_ word: String) -> String {
        let k = String(word.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
        return k.isEmpty ? word : k
    }

    /// How many leading words `a` and `b` share (LocalAgreement): the words two consecutive passes
    /// both heard.
    public static func agreed(_ a: [String], _ b: [String]) -> Int {
        var n = 0
        while n < a.count, n < b.count, key(a[n]) == key(b[n]) { n += 1 }
        return n
    }

    /// Whether `prefix`'s words start `whole`'s (exact text).
    public static func isPrefix(_ prefix: String, of whole: String) -> Bool {
        let p = words(prefix), w = words(whole)
        return p.count <= w.count && Array(w.prefix(p.count)) == p
    }

    public static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Words that may start a spoken slash command ("slash", "forward slash", "for slash"). A
    /// piece is never committed ending on one, so the command's name joins it in a later pass.
    static func startsCommand(_ word: String) -> Bool {
        if word.hasSuffix("/") { return true }
        return ["slash", "forward", "for", "four"].contains(key(word))
    }

    /// What goes between committed text and the next piece: a space, or nothing before
    /// punctuation that attaches (", and", ".") and after an opener ("(", "/").
    public static func separator(after previous: String, before next: String) -> String {
        guard let last = previous.last else { return "" }
        return Spacing.needsSpace(after: last, text: next) ? " " : ""
    }

    /// `next` with its first letter capitalized when `previous` ends a sentence: a pass that
    /// starts after a cut may not know a sentence just ended.
    /// A slash command or anything else that does not start with a letter is left alone.
    public static func continuing(_ next: String, after previous: String) -> String {
        guard endsSentence(previous), let i = next.firstIndex(where: { !"\"'“‘([".contains($0) }),
              next[i].isLetter, next[i].isLowercase else { return next }
        return next.replacingCharacters(in: i...i, with: next[i].uppercased())
    }

    static func endsSentence(_ text: String) -> Bool {
        var t = Substring(text)
        while let c = t.last, c.isWhitespace || "\"'”’)]".contains(c) { t = t.dropLast() }
        guard let last = t.last, ".!?".contains(last) else { return false }
        // "..." trails off rather than ending a sentence.
        return !(last == "." && t.dropLast().last == ".")
    }

    /// `text` in pieces of at most `limit` UTF-16 units, never splitting a character (emoji,
    /// accents, flags), for `CGEventKeyboardSetUnicodeString`, which takes 20 units per event.
    public static func keyChunks(_ text: String, limit: Int = 20) -> [String] {
        var out: [String] = []
        var cur = "", units = 0
        for ch in text {
            let n = ch.utf16.count
            if units + n > limit, !cur.isEmpty {
                out.append(cur)
                cur = ""
                units = 0
            }
            cur.append(ch)
            units += n
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }
}

public enum LiveTyping {
    /// Backspaces to send when a live dictation is cancelled: everything typed, but only while the
    /// same app and the same field have focus. A focus that cannot be read counts as changed, so
    /// nothing the user typed elsewhere is ever deleted.
    public static func backspacesOnCancel(typed: Int, sameApp: Bool, sameElement: Bool?) -> Int {
        typed > 0 && sameApp && sameElement == true ? typed : 0
    }
}

/// What live typing has put in the focused field and what to type next. The first piece gets a
/// leading space only when the text before the cursor needs one (as `Spacing.spaced` does for a
/// paste); later pieces bring their own separator; `closing()` adds the trailing space so the next
/// dictation follows on.
public struct LiveTypingText: Sendable, Equatable {
    public private(set) var typed = ""
    public let before: TextBeforeCursor

    public init(before: TextBeforeCursor) {
        self.before = before
    }

    /// The keystrokes for one committed piece (`separator` + `text` from the transcriber).
    public mutating func delta(text: String, separator: String) -> String {
        guard !text.isEmpty else { return "" }
        var out = text
        if typed.isEmpty {
            if case .character(let c) = before, Spacing.needsSpace(after: c, text: text) { out = " " + text }
        } else {
            out = separator + text
        }
        typed += out
        return out
    }

    /// The trailing space after the last piece; empty when nothing was typed.
    public mutating func closing() -> String {
        guard !typed.isEmpty else { return "" }
        let spaced = Spacing.spaced(String(typed.last!), before: .unknown)
        let tail = String(spaced.dropFirst())
        typed += tail
        return tail
    }

    /// Backspaces that remove everything typed: one per character, as text fields delete them.
    public var backspaces: Int { typed.count }
}

/// Where the pauses are, by energy, for engines that give no word timings.
public enum Silence {
    static let frame = 320 // 20 ms

    /// RMS of each 20 ms frame.
    static func frames(_ samples: ArraySlice<Float>) -> [Float] {
        var out: [Float] = []
        var i = samples.startIndex
        while i < samples.endIndex {
            let j = min(i + frame, samples.endIndex)
            out.append(rms(samples[i..<j]))
            i = j
        }
        return out
    }

    /// Below this a frame is quiet: a tenth of the loudest frame, and never above the floor that
    /// counts as silence for a whole dictation.
    static func threshold(_ levels: [Float]) -> Float {
        max(0.002, min(0.02, 0.1 * (levels.max() ?? 0)))
    }

    /// The middle of the last pause of at least `minimum` seconds in `samples`, as an index into
    /// the array; nil when there is none.
    public static func lastPause(in samples: ArraySlice<Float>, minimum: Double = 0.3) -> Int? {
        let levels = frames(samples)
        let quiet = threshold(levels)
        let need = max(1, Int((minimum * Double(AudioBuffer16k.sampleRate) / Double(frame)).rounded(.up)))
        var i = levels.count - 1
        while i >= 0 {
            guard levels[i] < quiet else { i -= 1; continue }
            var j = i
            while j > 0, levels[j - 1] < quiet { j -= 1 }
            if i - j + 1 >= need { return samples.startIndex + (j + i + 1) / 2 * frame }
            i = j - 1
        }
        return nil
    }

    /// Whether the last `seconds` of `samples` are quiet compared with the rest.
    public static func endsQuiet(_ samples: ArraySlice<Float>, seconds: Double) -> Bool {
        let n = Int(seconds * Double(AudioBuffer16k.sampleRate))
        guard samples.count > n else { return false }
        let levels = frames(samples)
        let quiet = threshold(levels)
        let tail = levels.suffix(n / frame)
        return !tail.isEmpty && tail.allSatisfy { $0 < quiet }
    }

    static func rms(_ s: ArraySlice<Float>) -> Float {
        guard !s.isEmpty else { return 0 }
        var sum: Float = 0
        for x in s { sum += x * x }
        return (sum / Float(s.count)).squareRoot()
    }
}
