import Foundation
import os

/// Store errors that aren't "the database is down" (`UtterError.databaseUnavailable`) or file I/O
/// (`UtterError.io`).
public enum StoreError: Error, LocalizedError, Sendable, Equatable {
    case invalid(String)
    case notFound(String)
    case timeout

    public var errorDescription: String? {
        switch self {
        case .invalid(let why): return why
        case .notFound(let what): return "not found: \(what)"
        case .timeout: return "the history database did not answer in time"
        }
    }
}

enum Eastern {
    static let timeZone = TimeZone(identifier: "America/New_York")!

    static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter
    }
}

/// Runs `operation` but gives up after `seconds`. Unlike a task group it does not wait for a stuck operation to
/// notice cancellation, so a hung database can never hold up dictation.
func withTimeout<T: Sendable>(
    seconds: Double, _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let done = OSAllocatedUnfairLock(initialState: false)
    let claim: @Sendable () -> Bool = { done.withLock { finished in defer { finished = true }; return !finished } }
    let workTask = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
        let timer = Task {
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            if !Task.isCancelled, claim() {
                workTask.withLock { $0?.cancel() }
                continuation.resume(throwing: StoreError.timeout)
            }
        }
        let work = Task {
            do {
                let value = try await operation()
                if claim() { continuation.resume(returning: value) }
            } catch {
                if claim() { continuation.resume(throwing: error) }
            }
            timer.cancel()
        }
        workTask.withLock { $0 = work }
    }
}
