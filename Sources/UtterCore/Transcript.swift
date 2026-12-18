import Foundation

/// One dictation: what the engine heard, what was inserted, and how it got there.
public struct Transcript: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var createdAt: Date
    /// Engine output, never changed after the fact.
    public var rawText: String
    /// After the corrector (and optional cleanup); what was inserted.
    public var finalText: String
    public var corrections: [Correction]
    public var engine: String
    public var model: String
    public var audioMs: Int
    public var latencyMs: Int
    public var appBundleId: String?
    public var appName: String?

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        rawText: String,
        finalText: String,
        corrections: [Correction] = [],
        engine: String,
        model: String,
        audioMs: Int,
        latencyMs: Int,
        appBundleId: String? = nil,
        appName: String? = nil
    ) {
        self.id = id
        self.createdAt = createdAt.roundedToMilliseconds()
        self.rawText = rawText
        self.finalText = finalText
        self.corrections = corrections
        self.engine = engine
        self.model = model
        self.audioMs = audioMs
        self.latencyMs = latencyMs
        self.appBundleId = appBundleId
        self.appName = appName
    }

    // Decoding goes through init so createdAt lands on the millisecond grid (exact round trips).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(UUID.self, forKey: .id),
            createdAt: try c.decode(Date.self, forKey: .createdAt),
            rawText: try c.decode(String.self, forKey: .rawText),
            finalText: try c.decode(String.self, forKey: .finalText),
            corrections: try c.decodeIfPresent([Correction].self, forKey: .corrections) ?? [],
            engine: try c.decode(String.self, forKey: .engine),
            model: try c.decode(String.self, forKey: .model),
            audioMs: try c.decode(Int.self, forKey: .audioMs),
            latencyMs: try c.decode(Int.self, forKey: .latencyMs),
            appBundleId: try c.decodeIfPresent(String.self, forKey: .appBundleId),
            appName: try c.decodeIfPresent(String.self, forKey: .appName))
    }
}

/// One replacement the corrector (or the user) made in a transcript.
public struct Correction: Codable, Sendable, Equatable, Hashable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// `casing`: a dictionary term's own capitalization put back ("novadb" -> NovaDB).
        case alias, phonetic, command, manual, casing
    }

    public var from: String
    public var to: String
    public var kind: Kind

    public init(from: String, to: String, kind: Kind) {
        self.from = from
        self.to = to
        self.kind = kind
    }
}
