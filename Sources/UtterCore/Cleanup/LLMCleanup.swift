import Foundation

/// Optional rewrite of the final text through an OpenAI-compatible chat model. Off by default.
/// Scaffold stub, owned by engines-alt.
public struct LLMCleanup: Sendable {
    public let config: Config.Cleanup

    public init(config: Config.Cleanup) {
        self.config = config
    }

    public func clean(_ text: String) async throws -> String {
        throw UtterError.notImplemented("LLMCleanup.clean")
    }
}
