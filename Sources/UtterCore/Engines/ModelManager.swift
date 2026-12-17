import CryptoKit
import Foundation

/// Downloads, verifies (sha256) and locates model files under `Paths.modelsDir`.
public struct ModelManager: Sendable {
    /// A Whisper model Utter can fetch and check.
    public struct WhisperModel: Sendable, Equatable {
        public let name: String
        public let url: URL
        public let sha256: String
        public let bytes: Int64
    }

    /// Known Whisper models (the name is `engine.whisper.model` in config).
    public static let whisperModels: [WhisperModel] = [
        WhisperModel(
            name: "large-v3-turbo",
            url: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin")!,
            sha256: "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69",
            bytes: 1_624_555_275),
    ]

    public let modelsDir: URL
    let catalog: [WhisperModel]

    public init(modelsDir: URL = Paths.modelsDir) {
        self.init(modelsDir: modelsDir, catalog: Self.whisperModels)
    }

    init(modelsDir: URL, catalog: [WhisperModel]) {
        self.modelsDir = modelsDir
        self.catalog = catalog
    }

    public func whisperModel(_ name: String) throws -> WhisperModel {
        guard let m = catalog.first(where: { $0.name == name }) else {
            throw UtterError.invalidConfig(
                "unknown Whisper model \(name); known: \(catalog.map(\.name).joined(separator: ", "))")
        }
        return m
    }

    /// Where the Whisper model `name` (e.g. `large-v3-turbo`) lives once installed.
    public func whisperModelURL(_ name: String) -> URL {
        modelsDir.appendingPathComponent("whisper/ggml-\(name).bin")
    }

    /// A cheap check (the file exists with the expected size). The full sha256 runs on download and install.
    public func isInstalled(whisperModel name: String) -> Bool {
        let size = Self.size(of: whisperModelURL(name))
        guard let m = try? whisperModel(name) else { return size != nil }
        return size == m.bytes
    }

    /// Downloads the model, reporting progress in 0...1, and verifies its checksum. An interrupted
    /// download leaves a `.part` file that the next call resumes.
    @discardableResult
    public func download(whisperModel name: String, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        let m = try whisperModel(name)
        let dest = whisperModelURL(name)
        if isInstalled(whisperModel: name) {
            progress(1)
            return dest
        }
        try Paths.ensureDirectory(dest.deletingLastPathComponent())
        let lock = try Self.lock(dest.deletingLastPathComponent())
        defer { close(lock) }
        if isInstalled(whisperModel: name) { // another process may have finished it just before we took the lock
            progress(1)
            return dest
        }
        let part = dest.appendingPathExtension("part")
        try await Downloader(url: m.url, file: part, total: m.bytes, progress: progress).run()
        let got = Self.size(of: part) ?? 0
        if got > m.bytes { try? FileManager.default.removeItem(at: part) }
        guard got == m.bytes else {
            throw UtterError.io("model download stopped early; run it again to resume (\(part.path))")
        }
        do {
            try Self.verify(part, sha256: m.sha256)
        } catch {
            try? FileManager.default.removeItem(at: part) // a corrupt partial would poison every resume
            throw error
        }
        try Self.replace(dest, with: part)
        return dest
    }

    /// Installs a model already on disk (hardlink, else copy) after checking its checksum.
    @discardableResult
    public func install(whisperModel name: String, from source: URL) throws -> URL {
        let m = try whisperModel(name)
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { throw UtterError.io("no file at \(source.path)") }
        try Self.verify(source, sha256: m.sha256)
        let dest = whisperModelURL(name)
        try Paths.ensureDirectory(dest.deletingLastPathComponent())
        let lock = try Self.lock(dest.deletingLastPathComponent())
        defer { close(lock) }
        if Self.sameFile(source, dest) { return dest }
        let tmp = dest.appendingPathExtension("installing")
        try? fm.removeItem(at: tmp)
        do {
            try fm.linkItem(at: source, to: tmp)
        } catch {
            do {
                try fm.copyItem(at: source, to: tmp)
            } catch {
                throw UtterError.io("cannot copy \(source.path) to \(tmp.path): \(error.localizedDescription)")
            }
        }
        try Self.replace(dest, with: tmp)
        return dest
    }

    public static func verify(_ file: URL, sha256 expected: String) throws {
        let actual = try sha256(of: file)
        guard actual == expected.lowercased() else {
            throw UtterError.io("checksum mismatch for \(file.path): expected \(expected), got \(actual)")
        }
    }

    public static func sha256(of file: URL) throws -> String {
        let h: FileHandle
        do {
            h = try FileHandle(forReadingFrom: file)
        } catch {
            throw UtterError.io("cannot read \(file.path): \(error.localizedDescription)")
        }
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 8 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// An exclusive lock on the model directory, so the app and the CLI never write the same file at once.
    /// The caller closes the returned descriptor to release it.
    private static func lock(_ dir: URL) throws -> Int32 {
        let fd = open(dir.path, O_RDONLY)
        guard fd >= 0 else { throw UtterError.io("cannot open \(dir.path)") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw UtterError.io("another Utter process is downloading or installing a model; try again when it finishes")
        }
        return fd
    }

    static func size(of url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    private static func sameFile(_ a: URL, _ b: URL) -> Bool {
        let fm = FileManager.default
        guard let x = try? fm.attributesOfItem(atPath: a.path), let y = try? fm.attributesOfItem(atPath: b.path) else {
            return false
        }
        return (x[.systemFileNumber] as? NSNumber) == (y[.systemFileNumber] as? NSNumber)
            && (x[.systemNumber] as? NSNumber) == (y[.systemNumber] as? NSNumber)
    }

    private static func replace(_ dest: URL, with src: URL) throws {
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.moveItem(at: src, to: dest)
        } catch {
            throw UtterError.io("cannot move \(src.path) to \(dest.path): \(error.localizedDescription)")
        }
    }
}

/// Streams one HTTP download into `file`, resuming from its current size with a Range request.
private final class Downloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let url: URL
    let file: URL
    let total: Int64
    let progress: @Sendable (Double) -> Void

    // Set before the task starts, then touched only from the session's serial delegate queue.
    private var handle: FileHandle?
    private var done: Int64 = 0
    private var reported: Int64 = 0
    private var failure: Error?
    private var cont: CheckedContinuation<Void, Error>?

    init(url: URL, file: URL, total: Int64, progress: @escaping @Sendable (Double) -> Void) {
        self.url = url
        self.file = file
        self.total = total
        self.progress = progress
    }

    func run() async throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: file.path) { fm.createFile(atPath: file.path, contents: nil) }
        done = ModelManager.size(of: file) ?? 0
        if done > total {
            let h = try FileHandle(forWritingTo: file)
            try h.truncate(atOffset: 0)
            try h.close()
            done = 0
        }
        report(force: true)
        if done == total { return }

        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        setRange(&request)
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                self.cont = c
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func setRange(_ r: inout URLRequest) {
        if done > 0 { r.setValue("bytes=\(done)-", forHTTPHeaderField: "Range") }
    }

    private func report(force: Bool = false) {
        guard force || done - reported >= 1 << 20 || done == total else { return }
        reported = done
        progress(total > 0 ? Double(done) / Double(total) : 0)
    }

    // Hugging Face redirects to a CDN; keep the Range header on the hop.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        var r = newRequest
        setRange(&r)
        completionHandler(r)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        do {
            guard status == 200 || status == 206 else { throw UtterError.io("model download failed: HTTP \(status)") }
            let h = try FileHandle(forWritingTo: file)
            handle = h
            if status == 206 {
                try h.seekToEnd()
            } else { // the server ignored the range: start over
                try h.truncate(atOffset: 0)
                done = 0
            }
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try handle?.write(contentsOf: data)
            done += Int64(data.count)
            report()
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        handle = nil
        if let e = failure ?? error {
            cont?.resume(throwing: e)
        } else {
            cont?.resume()
        }
        cont = nil
    }
}
