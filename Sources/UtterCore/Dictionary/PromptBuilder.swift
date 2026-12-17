import Foundation

/// Turns enabled dictionary terms into decode-time hints: a Whisper initial prompt, the Parakeet
/// vocabulary and the OpenAI `prompt` field. Commands are written as `/name`.
///
/// Scaffold stub (owned by the dict worker): keeps the given order, caps at `maxTerms`.
public enum PromptBuilder {
    public static func hints(for terms: [DictionaryTerm], maxTerms: Int) -> PromptHints {
        let words = terms.filter(\.enabled).prefix(max(0, maxTerms)).map(\.canonical)
        return PromptHints(terms: Array(words), text: words.joined(separator: ", "))
    }
}
