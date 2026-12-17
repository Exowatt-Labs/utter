// Ported from phi remote's dictionary (src/lib/dictionary/words.ts; Exowatt, Apache-2.0). Keep the
// two in step.
//
// Common English words (SCOWL up to size 50, with capitalized words and first names): dictation
// corrections leave them as heard unless the user listed them as a "heard as" spelling or they
// follow "slash". The list is decoded on first use (~70k words).

import Foundation

enum CommonWords {
    /// Everyday speech and tech words SCOWL's common list lacks; also never corrected.
    private static let extra = """
    ok okay yeah yep nope gonna wanna gotta kinda sorta lol um uh hmm
    app apps api apis repo repos config configs backend frontend dev devs prod env envs ui ux sdk cli
    url urls wifi iphone ipad ios macos android github gitlab slack email emails docker npm json yaml
    async login logout signup subagent subagents workflow workflows websocket localhost admin admins
    blog podcast emoji emojis website websites online offline inline startup startups
    """

    static let words: Set<String> = decode()

    private static func decode() -> Set<String> {
        var set = Set<String>(minimumCapacity: 71_000)
        let s = Array(commonWordsFrontCoded.utf8)
        var prev: [UInt8] = []
        var i = 0
        while i < s.count {
            let c = Int(s[i])
            let shared = c <= 57 ? c - 48 : c - 55 // '0'-'9' then 'A'-'Z'
            var j = i + 1
            while j < s.count && s[j] >= 97 { j += 1 } // the rest: lowercase letters
            prev = Array(prev.prefix(shared)) + s[(i + 1)..<j]
            set.insert(String(decoding: prev, as: UTF8.self))
            i = j
        }
        for w in JSString.splitOnSpace(extra) where !w.isEmpty { set.insert(w) }
        return set
    }

    /// `word` (any case, possessive 's ignored) is a common English word or a first name.
    static func contains(_ word: String) -> Bool {
        var w = word.lowercased()
        if JSString.hasPossessive(w) { w = String(w.unicodeScalars.dropLast(2)) }
        if words.contains(w) { return true }
        // Simple inflections of a listed word the list does not carry (repos -> repo, configs, apps).
        if JSString.jsLength(w) > 3, w.unicodeScalars.last == "s", words.contains(String(w.unicodeScalars.dropLast())) { return true }
        return false
    }

    static var count: Int { words.count }
}
