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
    /// both heard. A single word they spell differently counts as shared when the two words after
    /// it agree: a word an engine keeps respelling ("Watt", "Wat.", "Watch") would otherwise hold
    /// back everything after it. The latest pass's spelling is the one committed.
    public static func agreed(_ a: [String], _ b: [String]) -> Int {
        var n = 0
        while n < a.count, n < b.count {
            if key(a[n]) == key(b[n]) { n += 1; continue }
            guard n + 2 < a.count, n + 2 < b.count,
                  key(a[n + 1]) == key(b[n + 1]), key(a[n + 2]) == key(b[n + 2]) else { break }
            n += 1
        }
        return n
    }

    /// Where the new words start in a pass that heard the end of the committed text again (its
    /// context): right after the words whose letters repeat the most of the committed tail's
    /// letters, ending within a second of the cut (the nearest on a tie); by time when nothing
    /// repeats. Letters, not words, because a pass may join or split what was committed ("Ultra
    /// fast" heard again as "Ultrafast"), and not time alone, because timings drift between
    /// passes (a word moves by a quarter second) and would type a word twice or drop one.
    public static func firstNew(_ words: [TimedWord], committed: [String], cut: Double) -> Int {
        var best = (letters: 0, index: -1, distance: Double.infinity)
        let tailWords = committed.suffix(8).map(key)
        let tail = Array(tailWords.joined())
        // Lengths of whole committed words from the end: a match stops on a word boundary.
        var tailBounds = Set<Int>(), total = 0
        for w in tailWords.reversed() { total += w.count; tailBounds.insert(total) }
        if !words.isEmpty, !tail.isEmpty {
            var heard: [Character] = []
            var heardEnds: [Int] = []   // where each heard word ends in `heard`
            for j in 1...words.count {
                heard += key(words[j - 1].text)
                heardEnds.append(heard.count)
                let distance = abs(words[j - 1].end - cut)
                guard distance <= 1 else { continue }
                var n = 0
                while n < heard.count, n < tail.count, heard[heard.count - 1 - n] == tail[tail.count - 1 - n] { n += 1 }
                // Back off to a length that is whole words on both sides.
                let heardBounds = Set(heardEnds.map { heard.count - $0 } + [heard.count]).filter { $0 > 0 }
                guard let whole = tailBounds.intersection(heardBounds).filter({ $0 <= n }).max(),
                      whole >= key(committed.last!).count else { continue }
                if whole > best.letters || (whole == best.letters && distance < best.distance) { best = (whole, j, distance) }
            }
        }
        if best.index >= 0 { return best.index }
        // Nothing repeats (the pass did not hear the context, or heard it differently): a word
        // ending at or past the cut is new, unless it is the last committed word again, heard the
        // same or close ("vehicle" for "vehicles.", "Ultrafast" for "Ultra", "Jev" for "Jeff"),
        // overlapping the cut. The cut
        // can sit late (a period emitted into the pause), hence the slack.
        let last = committed.last.map(key) ?? ""
        return words.firstIndex { w in
            guard w.end > cut - 0.2 else { return false }
            let k = key(w.text)
            let sameStem = !last.isEmpty && (k == last || zip(k, last).prefix { $0 == $1 }.count >= min(2, last.count))
            return !(sameStem && w.start < cut + 0.1)
        } ?? words.count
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

    /// Whether `word` is the start of one of `terms` (squashed with `key`) and not all of it.
    static func startsTerm(_ word: String, _ terms: [String]) -> Bool {
        let k = key(word)
        guard k.count >= 2 else { return false }
        return terms.contains { $0.count > k.count && $0.hasPrefix(k) }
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

    /// Whether a word the engine placed at `start...end` seconds (from the start of the frames)
    /// has any loud frame around it. Timings mark when a token was emitted, which can be a few
    /// frames off the sound either way, so the span is widened.
    public static func heard(_ start: Double, _ end: Double, levels: [Float], threshold: Float) -> Bool {
        let perSecond = Double(AudioBuffer16k.sampleRate) / Double(frame)
        let a = max(0, Int(((start - 0.2) * perSecond).rounded(.down)))
        let b = min(levels.count, Int(((end + 0.3) * perSecond).rounded(.up)))
        guard a < b else { return true }
        return levels[a..<b].contains { $0 >= threshold }
    }

    /// How many of `words` come before the first hole: a stretch of loud audio of more than 0.2 s
    /// between two words (or before the first, from `from`) that the engine put no word in. A
    /// pass with a hole missed speech; what follows it waits for a pass that hears it. Times are
    /// seconds from the start of the frames.
    public static func beforeHole(_ words: [TimedWord], from: Double, levels: [Float], threshold: Float) -> Int {
        var start = from
        for (i, w) in words.enumerated() {
            if w.start - start > 0.5, loudSeconds(levels, from: start + 0.1, to: w.start - 0.1, threshold: threshold) > 0.2 {
                return i
            }
            start = w.end
        }
        return words.count
    }

    /// Seconds of loud frames between `from` and `to` (seconds from the start of the frames).
    public static func loudSeconds(_ levels: [Float], from: Double, to: Double, threshold: Float) -> Double {
        let perSecond = Double(AudioBuffer16k.sampleRate) / Double(frame)
        let a = max(0, Int(from * perSecond)), b = min(levels.count, Int(to * perSecond))
        guard a < b else { return 0 }
        return Double(levels[a..<b].filter { $0 >= threshold }.count) / perSecond
    }

    /// Whether the last `seconds` of frames are all below `threshold`.
    public static func quietTail(_ levels: [Float], seconds: Double, threshold: Float) -> Bool {
        let n = Int(seconds * Double(AudioBuffer16k.sampleRate) / Double(frame))
        guard levels.count > n, n > 0 else { return false }
        return levels.suffix(n).allSatisfy { $0 < threshold }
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
