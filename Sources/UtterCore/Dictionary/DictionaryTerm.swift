import Foundation

/// A word or slash command the user wants spelled their way.
public struct DictionaryTerm: Codable, Sendable, Identifiable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case word, command
    }

    public var id: UUID
    /// The spelling to insert, e.g. "Kubernetes" or "/deploy".
    public var canonical: String
    /// Explicit aliases the engine tends to produce instead ("cooper netties").
    public var heardAs: [String]
    public var kind: Kind
    public var enabled: Bool
    /// `user`, `import` or `agent`.
    public var source: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        canonical: String,
        heardAs: [String] = [],
        kind: Kind = .word,
        enabled: Bool = true,
        source: String = "user",
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.canonical = canonical
        self.heardAs = heardAs
        self.kind = kind
        self.enabled = enabled
        self.source = source
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}
