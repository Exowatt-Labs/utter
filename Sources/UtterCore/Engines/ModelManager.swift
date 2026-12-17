import Foundation

/// Downloads, verifies (sha256) and locates model files under `Paths.modelsDir`.
/// Scaffold stub, owned by the whisper worker.
public struct ModelManager: Sendable {
    public let modelsDir: URL

    public init(modelsDir: URL = Paths.modelsDir) {
        self.modelsDir = modelsDir
    }

    /// Where the Whisper model `name` (e.g. `large-v3-turbo`) lives once installed.
    public func whisperModelURL(_ name: String) -> URL {
        modelsDir.appendingPathComponent("whisper/ggml-\(name).bin")
    }

    public func isInstalled(whisperModel name: String) -> Bool {
        FileManager.default.fileExists(atPath: whisperModelURL(name).path)
    }

    /// Downloads the model, reporting progress in 0...1, and verifies its checksum.
    public func download(whisperModel name: String, progress: @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        throw UtterError.notImplemented("ModelManager.download")
    }

    /// Installs a model already on disk (hardlink, else copy) after checking its checksum.
    public func install(whisperModel name: String, from source: URL) throws -> URL {
        throw UtterError.notImplemented("ModelManager.install")
    }
}
