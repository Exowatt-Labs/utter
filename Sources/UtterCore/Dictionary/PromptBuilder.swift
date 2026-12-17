import Foundation

/// Turns enabled dictionary terms into decode-time hints: a Whisper initial prompt, the Parakeet
/// vocabulary and the OpenAI `prompt` field. Commands are written as `/name`.
///
/// The most recently changed terms come first (adding a word or fixing one bumps `updatedAt`), at
/// most `maxTerms`. The Whisper text is the spellings separated by commas and ending in a period,
/// the shape the on-device bench measured: Whisper copies the spellings it is shown.
public enum PromptBuilder {
    /// Whisper keeps only the last 224 prompt tokens, dropping the start of a longer prompt, which
    /// is where the most recent terms are. Made-up names run about 2.5 characters a token.
    static let textMaxCharacters = 500

    public static func hints(for terms: [DictionaryTerm], maxTerms: Int) -> PromptHints {
        let ordered = terms.filter(\.enabled).sorted { a, b in
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            return a.canonical.lowercased() < b.canonical.lowercased()
        }
        var seen = Set<String>()
        var spellings: [String] = []
        for t in ordered where spellings.count < maxTerms {
            let s = spelling(t)
            if s.isEmpty || !seen.insert(s.lowercased()).inserted { continue }
            spellings.append(s)
        }
        var text = ""
        for s in spellings {
            let next = text.isEmpty ? s : text + ", " + s
            if next.count + 1 > textMaxCharacters { break }
            text = next
        }
        return PromptHints(terms: spellings, text: text.isEmpty ? "" : text + ".")
    }

    /// The spelling to show the engine: a command as "/name", however it was stored.
    static func spelling(_ term: DictionaryTerm) -> String {
        switch term.kind {
        case .word:
            return JSString.trim(term.canonical)
        case .command:
            let name = Corrector.commandName(term.canonical)
            return name.isEmpty ? "" : "/" + name
        }
    }
}
