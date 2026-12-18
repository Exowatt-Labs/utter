import Foundation

/// The app's control socket speaks JSON lines: one request object per line in, one response
/// object per line out, over `Paths.controlSocket` (0600).
///
///     {"cmd":"status"}
///     {"cmd":"insert_test","text":"hello"}
///     {"cmd":"dictate_file","path":"/path/clip.wav"}
///     -> {"ok":true,"status":{...}}  or  {"ok":false,"error":"..."}
public enum ControlRequest: Sendable, Equatable {
    case status
    case start
    case stop
    case toggle
    case cancel
    /// Re-read config and dictionary.
    case reload
    /// Insert `text` at the cursor as if it had been dictated (no engine, not persisted).
    case insertTest(text: String)
    /// Run the full pipeline on a WAV file and insert the result: the e2e path without a mic.
    case dictateFile(path: String)

    public var command: String {
        switch self {
        case .status: return "status"
        case .start: return "start"
        case .stop: return "stop"
        case .toggle: return "toggle"
        case .cancel: return "cancel"
        case .reload: return "reload"
        case .insertTest: return "insert_test"
        case .dictateFile: return "dictate_file"
        }
    }

    public static let commands = ["status", "start", "stop", "toggle", "cancel", "reload", "insert_test", "dictate_file"]
}

extension ControlRequest: Codable {
    private enum CodingKeys: String, CodingKey {
        case cmd, text, path
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let cmd = try c.decode(String.self, forKey: .cmd)
        switch cmd {
        case "status": self = .status
        case "start": self = .start
        case "stop": self = .stop
        case "toggle": self = .toggle
        case "cancel": self = .cancel
        case "reload": self = .reload
        case "insert_test": self = .insertTest(text: try c.decode(String.self, forKey: .text))
        case "dictate_file": self = .dictateFile(path: try c.decode(String.self, forKey: .path))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .cmd, in: c,
                debugDescription: "unknown command \(cmd); expected one of \(Self.commands.joined(separator: ", "))")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(command, forKey: .cmd)
        switch self {
        case .insertTest(let text): try c.encode(text, forKey: .text)
        case .dictateFile(let path): try c.encode(path, forKey: .path)
        default: break
        }
    }
}

/// What the app is doing right now.
public enum DictationState: String, Codable, Sendable, CaseIterable {
    case idle, recording, transcribing
}

/// macOS privacy permissions the app needs. Values: `granted`, `denied`, `not_determined`.
public struct PermissionStatus: Codable, Sendable, Equatable {
    public var microphone: String
    public var accessibility: String
    public var inputMonitoring: String

    public init(microphone: String, accessibility: String, inputMonitoring: String) {
        self.microphone = microphone
        self.accessibility = accessibility
        self.inputMonitoring = inputMonitoring
    }
}

/// The app's answer to `status` (and the state after start/stop/toggle/cancel).
public struct AppStatus: Codable, Sendable, Equatable {
    public var state: DictationState
    public var engine: String
    public var model: String
    /// False while the model is loading or missing.
    public var engineReady: Bool
    /// What the engine is doing (`ready`, `loading`, `compiling 1/3, using parakeet`, ...).
    public var engineStatus: String?
    public var hotkey: String
    public var mode: Config.Hotkey.Mode
    /// `ready`, `unavailable` or `disabled` (history off).
    public var database: String
    /// Transcripts waiting in the spool for Postgres.
    public var spooled: Int
    public var version: String
    public var pid: Int32
    public var permissions: PermissionStatus?
    /// The microphone being recorded from (`Yeti`, `MacBook Pro Microphone (system default)`).
    public var microphone: String?

    public init(state: DictationState, engine: String, model: String, engineReady: Bool, engineStatus: String? = nil,
                hotkey: String, mode: Config.Hotkey.Mode, database: String, spooled: Int,
                version: String = UtterVersion.current, pid: Int32 = ProcessInfo.processInfo.processIdentifier,
                permissions: PermissionStatus? = nil, microphone: String? = nil) {
        self.state = state
        self.engine = engine
        self.model = model
        self.engineReady = engineReady
        self.engineStatus = engineStatus
        self.hotkey = hotkey
        self.mode = mode
        self.database = database
        self.spooled = spooled
        self.version = version
        self.pid = pid
        self.permissions = permissions
        self.microphone = microphone
    }
}

/// `{ok, error?, status?, transcript?, message?}`. Absent fields are omitted from the JSON.
public struct ControlResponse: Codable, Sendable, Equatable {
    public var ok: Bool
    public var error: String?
    public var status: AppStatus?
    /// Set by `dictate_file`.
    public var transcript: Transcript?
    public var message: String?

    public init(ok: Bool, error: String? = nil, status: AppStatus? = nil, transcript: Transcript? = nil, message: String? = nil) {
        self.ok = ok
        self.error = error
        self.status = status
        self.transcript = transcript
        self.message = message
    }

    public static func success(status: AppStatus? = nil, transcript: Transcript? = nil, message: String? = nil) -> ControlResponse {
        ControlResponse(ok: true, status: status, transcript: transcript, message: message)
    }

    public static func failure(_ error: String) -> ControlResponse {
        ControlResponse(ok: false, error: error)
    }
}

/// Encodes and decodes single JSON lines for the control socket.
public enum ControlCodec {
    /// Compact JSON followed by "\n". JSONEncoder never emits raw newlines inside strings.
    public static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        var data = try UtterJSON.encoder().encode(value)
        data.append(0x0A)
        return data
    }

    /// Decodes one line (a trailing newline is fine).
    public static func decode<T: Decodable>(_ type: T.Type, from line: Data) throws -> T {
        var line = line
        while let last = line.last, last == 0x0A || last == 0x0D { line.removeLast() }
        return try UtterJSON.decoder().decode(type, from: line)
    }
}
