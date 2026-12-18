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

// MARK: - Phonon-2

extension ModelManager {
    /// One file of a model folder, checked by size (cheap, `isInstalled`) and sha256 (on download and install).
    public struct ModelFile: Sendable, Equatable {
        public let path: String
        public let sha256: String
        public let bytes: Int64
    }

    /// FermionResearch/Phonon-2-CoreML, pinned to one revision: the files phonon-coreml reads, plus
    /// the weights' license and notice (CC-BY-4.0 asks for attribution to travel with them).
    public static let phononRepo = "FermionResearch/Phonon-2-CoreML"
    public static let phononRevision = "48af304c8db8bcc25307c206c199612f48479954"
    public static let phononFolder = "Phonon-2-CoreML"
    public static let phononFiles: [ModelFile] = [
        ModelFile(path: "manifest.json", sha256: "ab3fb5dfd3fc07b1d8a24379d04418f458d0443ba6359d3a5ab2f098a7d64089", bytes: 1_428),
        ModelFile(path: "decoder.bin", sha256: "36fa7202dda85c603af60d930ab88d7e9f0d2a619490aff46f5384db924cfa70", bytes: 13_301_279),
        ModelFile(path: "Phonon-2.mlpackage/Manifest.json", sha256: "6ebc9309aea0e16bda9c7558521fef6307fac0afba9a5b4959fea45ed7cd0429", bytes: 617),
        ModelFile(path: "Phonon-2.mlpackage/Data/com.apple.CoreML/model.mlmodel",
                  sha256: "4f6790ec94fe4429b10397c013563d0a51119953ff6d3da466bbcb23a25dee2a", bytes: 2_500_482),
        ModelFile(path: "Phonon-2.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
                  sha256: "93aa991318a00ed492fdbb724e7bca4e6a69c6cf671ab4f14a14ef6101e7648b", bytes: 329_186_560),
        ModelFile(path: "NOTICE", sha256: "b468a23a1ce2c5181ea4050432bb68713a6468ce2e452927228d24f3d56226be", bytes: 3_084),
        ModelFile(path: "LICENSE-WEIGHTS-CC-BY-4.0.txt", sha256: "9ba9550ad48438d0836ddab3da480b3b69ffa0aac7b7878b5a0039e7ab429411", bytes: 18_657),
    ]

    /// `<models>/Phonon-2-CoreML`.
    public var phononModelDir: URL { modelsDir.appendingPathComponent(Self.phononFolder, isDirectory: true) }

    /// Every file is there with the expected size.
    public var isPhononInstalled: Bool {
        Self.phononFiles.allSatisfy { Self.size(of: phononModelDir.appendingPathComponent($0.path)) == $0.bytes }
    }

    /// Downloads the folder from Hugging Face file by file into `<folder>.download` (each file
    /// resumes from its `.part` and is sha256-checked), then moves it into place.
    @discardableResult
    public func downloadPhonon(progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        let dest = phononModelDir
        if isPhononInstalled {
            progress(1)
            return dest
        }
        try Paths.ensureDirectory(modelsDir)
        let lock = try Self.lock(modelsDir)
        defer { close(lock) }
        if isPhononInstalled {
            progress(1)
            return dest
        }
        let staging = modelsDir.appendingPathComponent(Self.phononFolder + ".download", isDirectory: true)
        let total = Self.phononFiles.reduce(0) { $0 + $1.bytes }
        var done: Int64 = 0
        for f in Self.phononFiles {
            let file = staging.appendingPathComponent(f.path)
            try Paths.ensureDirectory(file.deletingLastPathComponent())
            if Self.size(of: file) == f.bytes, (try? Self.verify(file, sha256: f.sha256)) != nil {
                done += f.bytes
                continue
            }
            let part = file.appendingPathExtension("part")
            let url = URL(string: "https://huggingface.co/\(Self.phononRepo)/resolve/\(Self.phononRevision)/\(f.path)")!
            let before = done
            try await Downloader(url: url, file: part, total: f.bytes) { p in
                progress(Double(before + Int64(p * Double(f.bytes))) / Double(total))
            }.run()
            guard Self.size(of: part) == f.bytes else {
                if (Self.size(of: part) ?? 0) > f.bytes { try? FileManager.default.removeItem(at: part) }
                throw UtterError.io("model download stopped early; run it again to resume (\(part.path))")
            }
            do {
                try Self.verify(part, sha256: f.sha256)
            } catch {
                try? FileManager.default.removeItem(at: part)
                throw error
            }
            try Self.replace(file, with: part)
            done += f.bytes
        }
        try Self.replace(dest, with: staging)
        progress(1)
        return dest
    }

    /// Installs a Phonon-2-CoreML folder already on disk (for example from `hf download`): each
    /// file is sha256-checked, then cloned (APFS: instant, no extra space) or copied.
    @discardableResult
    public func installPhonon(from source: URL) throws -> URL {
        let fm = FileManager.default
        let dest = phononModelDir
        if source.standardizedFileURL.path == dest.standardizedFileURL.path, isPhononInstalled { return dest }
        for f in Self.phononFiles {
            let file = source.appendingPathComponent(f.path)
            guard fm.fileExists(atPath: file.path) else {
                throw UtterError.engineUnavailable("\(source.path) is not a Phonon-2-CoreML folder: \(f.path) is missing")
            }
            try Self.verify(file, sha256: f.sha256)
        }
        try Paths.ensureDirectory(modelsDir)
        let lock = try Self.lock(modelsDir)
        defer { close(lock) }
        let staging = modelsDir.appendingPathComponent(Self.phononFolder + ".installing", isDirectory: true)
        try? fm.removeItem(at: staging)
        for f in Self.phononFiles {
            let to = staging.appendingPathComponent(f.path)
            try Paths.ensureDirectory(to.deletingLastPathComponent())
            do {
                try fm.copyItem(at: source.appendingPathComponent(f.path), to: to)
            } catch {
                throw UtterError.io("cannot copy \(f.path) to \(to.path): \(error.localizedDescription)")
            }
        }
        try Self.replace(dest, with: staging)
        return dest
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
