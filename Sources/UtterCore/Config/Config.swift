import Foundation

/// `~/.config/utter/config.json`. Every field has a default, so a partial file is fine; unknown
/// keys are rejected (see ConfigStore). The JSON keys are the property names below.
public struct Config: Codable, Sendable, Equatable {
    public var hotkey = Hotkey()
    public var engine = Engine()
    public var dictionary = DictionarySettings()
    public var cleanup = Cleanup()
    public var insert = Insert()
    public var history = History()
    public var ui = UI()
    public var live = Live()
    public var audio = Audio()

    public init() {}

    public static let `default` = Config()

    public struct Hotkey: Codable, Sendable, Equatable {
        /// A modifier-only key (`right_option`, `left_option`, `right_command`, `fn`,
        /// `right_control`, `right_shift`) or a chord like `ctrl+opt+space`. See `HotkeySpec`.
        public var key = "right_option"
        public var mode = Mode.hybrid
        /// Hybrid mode: holding longer than this is push-to-talk, a shorter tap toggles.
        public var holdThresholdMs = 300

        public enum Mode: String, Codable, Sendable, CaseIterable {
            case hold, toggle, hybrid
        }

        public init() {}
    }

    public struct Engine: Codable, Sendable, Equatable {
        /// `parakeet` (default: best for live dictation), `phonon` (fastest per pass, drops words when
        /// streaming), `whisper` (most accurate) or `openai`.
        public var active = "parakeet"
        public var whisper = Whisper()
        public var parakeet = Parakeet()
        public var openai = OpenAI()

        public static let ids = ["phonon", "parakeet", "whisper", "openai"]

        public init() {}

        public struct Whisper: Codable, Sendable, Equatable {
            public var model = "large-v3-turbo"
            public var language = "en"
            public var usePrompt = true
            public var promptMaxTerms = 60
            public init() {}
        }

        public struct Parakeet: Codable, Sendable, Equatable {
            public var useVocabulary = true
            public init() {}
        }

        public struct OpenAI: Codable, Sendable, Equatable {
            public var baseURL = ""
            public var model = ""
            /// A 0600 file holding the key; `UTTER_OPENAI_API_KEY` wins when set.
            public var apiKeyFile = ""
            public var sendPrompt = true
            public var timeoutSeconds = 20
            public init() {}
        }
    }

    public struct DictionarySettings: Codable, Sendable, Equatable {
        public var enabled = true
        public var phonetic = true
        public init() {}
    }

    public struct Cleanup: Codable, Sendable, Equatable {
        public var enabled = false
        public var baseURL = ""
        public var model = ""
        public var apiKeyFile = ""
        public var prompt = ""
        public init() {}
    }

    public struct Insert: Codable, Sendable, Equatable {
        /// `paste` (pasteboard + Cmd-V, AX fallback) or `accessibility` (AX selected text only).
        public var method = Method.paste
        public var restoreClipboard = true
        public var restoreDelayMs = 400

        public enum Method: String, Codable, Sendable, CaseIterable {
            case paste, accessibility
        }

        public init() {}
    }

    public struct History: Codable, Sendable, Equatable {
        public var enabled = true
        /// Empty: Utter runs its own Postgres (a private cluster in Application Support, Unix
        /// socket only; see ManagedPostgres). Or a server: postgres://localhost:5432/utter.
        public var databaseURL = ""
        public var retentionDays = 18
        public var maxBytes: Int64 = 10_737_418_240
        public init() {}
    }

    /// Live dictation: transcribe while you talk, type words as they settle.
    public struct Live: Codable, Sendable, Equatable {
        /// Transcribe while recording. Off: one pass over the whole recording after the key is released.
        public var enabled = true
        /// Type settled words into the focused app as you talk (key events, no clipboard). Off: the
        /// text is pasted after the key is released (`insert.method`). LLM cleanup implies off.
        public var typing = true
        /// Show the words so far in the recording pill.
        public var preview = true
        /// How often to re-transcribe while recording.
        public var intervalMs = 250
        public init() {}
    }

    /// Which microphone to record from.
    public struct Audio: Codable, Sendable, Equatable {
        /// Empty for the system default input, or a microphone's name (as `utter mic list` shows
        /// it) or Core Audio UID. A chosen microphone that is not connected falls back to the
        /// system default until it is back.
        public var inputDevice = ""
        public init() {}
    }

    public struct UI: Codable, Sendable, Equatable {
        public var showPill = true
        public var sounds = false
        public var launchAtLogin = true
        public init() {}
    }
}
