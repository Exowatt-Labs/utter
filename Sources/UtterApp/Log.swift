import Foundation
import os

/// App log: the unified log (subsystem com.exowatt.utter), plus stderr when
/// run from a terminal or headless. Never logs transcript text or keystrokes.
enum Log {
    private static let logger = Logger(subsystem: "com.exowatt.utter", category: "app")
    nonisolated(unsafe) static var echo = isatty(STDERR_FILENO) == 1

    static func info(_ message: String) {
        logger.info("\(message, privacy: .public)")
        if echo { FileHandle.standardError.write(Data("utter: \(message)\n".utf8)) }
    }

    static func warning(_ message: String) {
        logger.warning("\(message, privacy: .public)")
        if echo { FileHandle.standardError.write(Data("utter: warning: \(message)\n".utf8)) }
    }

    static func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
        if echo { FileHandle.standardError.write(Data("utter: error: \(message)\n".utf8)) }
    }
}
