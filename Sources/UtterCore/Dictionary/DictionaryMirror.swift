import Foundation

/// The dictionary as a JSON file (`Paths.dictionaryMirror`), rewritten after every change: the app
/// watches it to reload, and the words stay readable (and usable) while Postgres is down.
///
/// Format: a JSON array of `DictionaryTerm`, sorted by canonical spelling, dates as ISO 8601
/// (UtterJSON).
public struct DictionaryMirror: Sendable {
    public let url: URL

    public init(url: URL = Paths.dictionaryMirror) {
        self.url = url
    }

    /// The terms in the file; none when there is no file yet.
    public func read() throws -> [DictionaryTerm] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            return try UtterJSON.decoder().decode([DictionaryTerm].self, from: Data(contentsOf: url))
        } catch {
            throw UtterError.io("cannot read \(url.path): \(error.localizedDescription)")
        }
    }

    /// Replaces the file in one step (a temporary file next to it, then rename), mode 0600, so a
    /// reader never sees half a file.
    public func write(_ terms: [DictionaryTerm]) throws {
        let dir = url.deletingLastPathComponent()
        try Paths.ensureDirectory(dir)
        let sorted = terms.sorted {
            let a = $0.canonical.lowercased(), b = $1.canonical.lowercased()
            return a != b ? a < b : $0.canonical < $1.canonical
        }
        let data = try UtterJSON.encoder(pretty: true).encode(sorted)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw UtterError.io("cannot write \(tmp.path)")
        }
        if rename(tmp.path, url.path) != 0 {
            let reason = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: tmp)
            throw UtterError.io("cannot replace \(url.path): \(reason)")
        }
    }
}
