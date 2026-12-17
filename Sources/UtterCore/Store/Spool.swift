import Foundation

public struct SpoolDrainReport: Codable, Sendable, Equatable {
    /// Complete lines read from the spool.
    public var lines: Int
    public var inserted: Int
    /// Lines whose id was already in the database (an earlier drain or a retried insert).
    public var duplicates: Int
    /// Lines that weren't valid transcripts; moved to `<spool>.rejected` instead of being dropped.
    public var rejected: Int
    /// Another process was draining; nothing was done.
    public var busy: Bool
}

/// Transcripts that couldn't reach Postgres, one JSON object per line in a 0600 file. The app and the CLI may
/// append and drain at the same time: appends and compaction share an exclusive `flock` on `<spool>.lock`, and
/// only one process drains at a time (`<spool>.drain`). The spool is only shortened after every line it
/// covered was inserted, and inserts are idempotent, so a crash mid-drain just replays.
public actor Spool {
    public nonisolated let url: URL
    private var lockURL: URL { URL(fileURLWithPath: url.path + ".lock") }
    private var drainLockURL: URL { URL(fileURLWithPath: url.path + ".drain") }
    private var rejectedURL: URL { URL(fileURLWithPath: url.path + ".rejected") }

    public init(url: URL = Paths.spoolFile) {
        self.url = url
    }

    /// Appends one transcript as a line (flushed to disk before returning).
    public func append(_ transcript: Transcript) throws {
        var line = try UtterJSON.encoder().encode(transcript)
        line.append(0x0A)
        try ensureDirectory()
        try FileLock.withExclusive(lockURL) {
            let fd = open(url.path, O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC, 0o600) // read: peek at the last byte
            guard fd >= 0 else { throw UtterError.io("can't open spool \(url.path): \(errnoText())") }
            defer { close(fd) }
            fchmod(fd, 0o600)
            // A writer that died mid-line left no newline; start a fresh line so this record stays readable.
            let end = lseek(fd, 0, SEEK_END)
            if end > 0 {
                var last: UInt8 = 0
                if pread(fd, &last, 1, end - 1) == 1, last != 0x0A { line.insert(0x0A, at: 0) }
            }
            try writeAll(fd, line)
            fsync(fd)
        }
    }

    /// Number of complete lines waiting.
    public func count() -> Int {
        guard let data = try? Data(contentsOf: url) else { return 0 }
        return data.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
    }

    /// Inserts every spooled transcript (ON CONFLICT DO NOTHING) and removes the lines it handled.
    /// Returns how many lines were drained.
    @discardableResult
    public func drain(into store: TranscriptStore) async throws -> Int {
        try await drainReport(into: store).lines
    }

    /// `drain` with the details. Removes exactly the lines it read; lines appended meanwhile stay for the next
    /// drain. Throws, leaving the spool untouched, if any insert fails.
    public func drainReport(into store: TranscriptStore) async throws -> SpoolDrainReport {
        var result = SpoolDrainReport(lines: 0, inserted: 0, duplicates: 0, rejected: 0, busy: false)
        guard FileManager.default.fileExists(atPath: url.path) else { return result }
        try ensureDirectory()
        guard let drainLock = try FileLock.tryExclusive(drainLockURL) else {
            result.busy = true
            return result
        }
        defer { drainLock.unlock() }

        let snapshot: Data = try FileLock.withExclusive(lockURL) {
            guard let data = FileManager.default.contents(atPath: url.path),
                  let lastNewline = data.lastIndex(of: 0x0A) else { return Data() }
            return data.prefix(through: lastNewline)
        }
        guard !snapshot.isEmpty else { return result }

        let decoder = UtterJSON.decoder()
        var rejected = Data()
        for line in snapshot.split(separator: 0x0A, omittingEmptySubsequences: true) {
            result.lines += 1
            guard let transcript = try? decoder.decode(Transcript.self, from: Data(line)) else {
                result.rejected += 1
                rejected.append(contentsOf: line)
                rejected.append(0x0A)
                continue
            }
            if try await store.insert(transcript) { result.inserted += 1 } else { result.duplicates += 1 }
        }
        if !rejected.isEmpty { try appendRaw(rejected, to: rejectedURL) }

        try FileLock.withExclusive(lockURL) {
            let current = FileManager.default.contents(atPath: url.path) ?? Data()
            // Someone replaced the file under us; keep what is there rather than cutting the wrong bytes.
            guard current.count >= snapshot.count, current.prefix(snapshot.count) == snapshot else { return }
            let rest = current.dropFirst(snapshot.count)
            if rest.isEmpty {
                guard truncate(url.path, 0) == 0 else { throw UtterError.io("can't truncate spool: \(errnoText())") }
            } else {
                // Appenders open the path only while holding the lock, so a rename here can't lose a line.
                let tmp = URL(fileURLWithPath: url.path + ".tmp")
                try Data(rest).write(to: tmp)
                chmod(tmp.path, 0o600)
                guard rename(tmp.path, url.path) == 0 else { throw UtterError.io("can't replace spool: \(errnoText())") }
            }
        }
        return result
    }

    private func ensureDirectory() throws {
        try Paths.ensureDirectory(url.deletingLastPathComponent())
    }

    private func appendRaw(_ data: Data, to target: URL) throws {
        let fd = open(target.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw UtterError.io("can't open \(target.path): \(errnoText())") }
        defer { close(fd) }
        try writeAll(fd, data)
    }
}

private func writeAll(_ fd: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
        var offset = 0
        while offset < buffer.count {
            let n = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                throw UtterError.io("write failed: \(errnoText())")
            }
            offset += n
        }
    }
}

private func errnoText() -> String { String(cString: strerror(errno)) }

/// An advisory `flock` on a separate lock file, shared between processes.
struct FileLock {
    let fd: Int32

    static func withExclusive<T>(_ url: URL, _ body: () throws -> T) throws -> T {
        let lock = try open(url, blocking: true)!
        defer { lock.unlock() }
        return try body()
    }

    /// nil when another process holds the lock.
    static func tryExclusive(_ url: URL) throws -> FileLock? { try open(url, blocking: false) }

    private static func open(_ url: URL, blocking: Bool) throws -> FileLock? {
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw UtterError.io("can't open lock \(url.path): \(errnoText())") }
        while flock(fd, LOCK_EX | (blocking ? 0 : LOCK_NB)) != 0 {
            if errno == EINTR { continue }
            let failure = errno
            close(fd)
            if failure == EWOULDBLOCK { return nil }
            throw UtterError.io("can't lock \(url.path): \(String(cString: strerror(failure)))")
        }
        return FileLock(fd: fd)
    }

    func unlock() {
        flock(fd, LOCK_UN)
        close(fd)
    }
}
