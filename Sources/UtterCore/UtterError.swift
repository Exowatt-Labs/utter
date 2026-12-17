import Foundation

/// Errors shared across Utter. Each case carries a message a user can act on.
public enum UtterError: Error, LocalizedError, Sendable, Equatable {
    case notImplemented(String)
    case invalidConfig(String)
    case databaseUnavailable(String)
    case engineUnavailable(String)
    case io(String)

    public var errorDescription: String? {
        switch self {
        case .notImplemented(let what): return "\(what) is not implemented yet"
        case .invalidConfig(let msg): return "invalid config: \(msg)"
        case .databaseUnavailable(let msg): return "database unavailable: \(msg)"
        case .engineUnavailable(let msg): return "engine unavailable: \(msg)"
        case .io(let msg): return msg
        }
    }
}
