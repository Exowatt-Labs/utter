import Foundation
import Testing
@testable import UtterCore

@Suite struct ModelManagerTests {
    let dir: URL

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("utter-models-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func source(_ text: String) throws -> URL {
        let url = dir.appendingPathComponent("source.bin")
        try Data(text.utf8).write(to: url)
        return url
    }

    private func manager(sha256: String, bytes: Int64) -> ModelManager {
        let model = ModelManager.WhisperModel(name: "tiny-test", url: URL(string: "https://example.invalid/m.bin")!,
                                              sha256: sha256, bytes: bytes)
        return ModelManager(modelsDir: dir.appendingPathComponent("Models"), catalog: [model])
    }

    private let helloSha = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"

    @Test func sha256OfFile() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try ModelManager.sha256(of: source("hello")) == helloSha)
    }

    @Test func installHardlinksAfterVerifying() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try source("hello")
        let m = manager(sha256: helloSha, bytes: 5)
        #expect(!m.isInstalled(whisperModel: "tiny-test"))
        let dest = try m.install(whisperModel: "tiny-test", from: src)
        #expect(dest == m.whisperModelURL("tiny-test"))
        #expect(dest.lastPathComponent == "ggml-tiny-test.bin")
        #expect(m.isInstalled(whisperModel: "tiny-test"))
        let attrs = try FileManager.default.attributesOfItem(atPath: dest.path)
        #expect((attrs[.referenceCount] as? NSNumber)?.intValue == 2, "same volume: a hardlink, not a copy")
        // installing again from the same file is a no-op
        #expect(try m.install(whisperModel: "tiny-test", from: src) == dest)
        #expect(try String(contentsOf: dest, encoding: .utf8) == "hello")
    }

    @Test func installRejectsWrongChecksum() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try source("not the model")
        let m = manager(sha256: String(repeating: "0", count: 64), bytes: 13)
        let error = #expect(throws: UtterError.self) { try m.install(whisperModel: "tiny-test", from: src) }
        #expect("\(String(describing: error))".contains("checksum mismatch"))
        #expect(!FileManager.default.fileExists(atPath: m.whisperModelURL("tiny-test").path))
    }

    @Test func isInstalledChecksSize() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = manager(sha256: String(repeating: "0", count: 64), bytes: 6)
        let dest = m.whisperModelURL("tiny-test")
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: dest)
        #expect(!m.isInstalled(whisperModel: "tiny-test"), "a truncated file is not installed")
    }

    @Test func unknownModel() {
        let error = #expect(throws: UtterError.self) { try ModelManager().whisperModel("nope") }
        #expect("\(String(describing: error))".contains("large-v3-turbo"))
        #expect(ModelManager.whisperModels.map(\.name) == ["large-v3-turbo"])
    }
}
