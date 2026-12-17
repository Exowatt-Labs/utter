import Foundation

/// Fixes dictated text using the user's dictionary: spoken slash commands, heard-as aliases and
/// conservative phonetic matches. A port of phi remote's dictionary corrector.
///
/// Scaffold stub: returns the text unchanged. Owned by the dict worker.
public final class Corrector: Sendable {
    private let terms: [DictionaryTerm]

    public init(terms: [DictionaryTerm]) {
        self.terms = terms.filter(\.enabled)
    }

    public func correct(_ text: String) -> (text: String, corrections: [Correction]) {
        (text, [])
    }
}
