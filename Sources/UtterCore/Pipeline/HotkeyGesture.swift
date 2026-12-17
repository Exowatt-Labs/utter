import Foundation

/// Turns hotkey edges into dictation actions for the three modes. Pure, so
/// every rule is tested without an event tap.
///
/// Recording always starts on key-down, so nothing said right after the
/// press is lost. What the release means depends on the mode and on how
/// long the key was held:
///
/// | mode   | release after a hold ≥ threshold | release after a quick tap |
/// |--------|----------------------------------|---------------------------|
/// | hold   | stop and transcribe              | cancel (a stray tap)      |
/// | toggle | keep recording (latched)         | keep recording (latched)  |
/// | hybrid | stop and transcribe              | keep recording (latched)  |
///
/// While latched, the next tap of the hotkey stops and transcribes (on its
/// release, so a shortcut typed on the hotkey can still be told apart).
/// Esc cancels at any point.
///
/// A press while another modifier is held, or another key or modifier while
/// the hotkey is down, is a shortcut (⌥E, ⌥⌘V), not dictation: a recording
/// that press started is cancelled and the rest of the hold is ignored. A
/// latched recording survives such a shortcut.
public struct HotkeyGesture: Sendable {
    public enum Mode: String, CaseIterable, Sendable {
        case hold, toggle, hybrid
    }

    public enum Input: Equatable, Sendable {
        /// The hotkey went down. `othersHeld`: another modifier was already down.
        case keyDown(othersHeld: Bool)
        case keyUp
        /// Another key or modifier changed while the hotkey was down.
        case otherKey
        case escape
        /// From the control socket or the menu.
        case commandStart, commandStop, commandToggle, commandCancel
    }

    public enum Action: Equatable, Sendable {
        /// Start capturing.
        case start
        /// Stop capturing and transcribe.
        case stop
        /// Stop capturing and discard.
        case cancel
        /// A tap latched the recording on; capture keeps running.
        case latched
    }

    enum Phase: Equatable {
        case idle
        /// Key down, recording since `since` (seconds, monotonic).
        case pressed(since: TimeInterval)
        /// Recording with the key up.
        case latched
        /// Recording; the key is down again and will stop it on release.
        case unlatching
        /// Recording; the key is down as part of a shortcut.
        case latchedShortcut
        /// Not recording; the key is down but this hold means nothing.
        case ignoring
    }

    public var mode: Mode
    /// Holds at least this long are push-to-talk; shorter ones are taps.
    public var holdThreshold: TimeInterval
    private(set) var phase: Phase = .idle

    public init(mode: Mode, holdThreshold: TimeInterval) {
        self.mode = mode
        self.holdThreshold = holdThreshold
    }

    /// Whether a recording is running as far as the gesture knows.
    public var isRecording: Bool {
        switch phase {
        case .pressed, .latched, .unlatching, .latchedShortcut: return true
        case .idle, .ignoring: return false
        }
    }

    /// Feeds one input at `time` (seconds on a monotonic clock).
    public mutating func handle(_ input: Input, at time: TimeInterval) -> Action? {
        switch (phase, input) {
        // Key edges, not recording.
        case (.idle, .keyDown(let othersHeld)):
            if othersHeld {
                phase = .ignoring
                return nil
            }
            phase = .pressed(since: time)
            return .start
        case (.ignoring, .keyUp):
            phase = .idle
            return nil

        // Key edges, recording from this press.
        case (.pressed(let since), .keyUp):
            let wasTap = time - since < holdThreshold
            switch (mode, wasTap) {
            case (.hold, true):
                phase = .idle
                return .cancel
            case (.hold, false), (.hybrid, false):
                phase = .idle
                return .stop
            case (.toggle, _), (.hybrid, true):
                phase = .latched
                return .latched
            }
        case (.pressed, .otherKey), (.pressed, .escape):
            phase = .ignoring
            return .cancel

        // Key edges, latched.
        case (.latched, .keyDown(let othersHeld)):
            phase = othersHeld ? .latchedShortcut : .unlatching
            return nil
        case (.unlatching, .keyUp):
            phase = .idle
            return .stop
        case (.unlatching, .otherKey):
            phase = .latchedShortcut
            return nil
        case (.latchedShortcut, .keyUp):
            phase = .latched
            return nil
        case (.latched, .escape):
            phase = .idle
            return .cancel
        case (.unlatching, .escape), (.latchedShortcut, .escape):
            phase = .ignoring
            return .cancel

        // Commands.
        case (.idle, .commandStart), (.idle, .commandToggle):
            phase = .latched
            return .start
        case (.ignoring, .commandStart), (.ignoring, .commandToggle):
            // The key is still down; its release must not stop this recording.
            phase = .latchedShortcut
            return .start
        case (.latched, .commandStop), (.latched, .commandToggle):
            phase = .idle
            return .stop
        case (.pressed, .commandStop), (.pressed, .commandToggle),
             (.unlatching, .commandStop), (.unlatching, .commandToggle),
             (.latchedShortcut, .commandStop), (.latchedShortcut, .commandToggle):
            phase = .ignoring
            return .stop
        case (.latched, .commandCancel):
            phase = .idle
            return .cancel
        case (.pressed, .commandCancel), (.unlatching, .commandCancel), (.latchedShortcut, .commandCancel):
            phase = .ignoring
            return .cancel

        default:
            // A repeated down, an up with no down seen, a key outside a
            // recording, or a command that does not apply.
            return nil
        }
    }

    /// Forgets the current gesture (a new binding, or capture failed to
    /// start). A recording in progress is cancelled.
    public mutating func reset() -> Action? {
        defer { phase = .idle }
        return isRecording ? .cancel : nil
    }

    /// What one `flagsChanged` event (key code + `CGEventFlags` bits) means
    /// for a modifier hotkey `key`, given whether it is already held.
    /// - Press: the key's code arrives with its flag set (fn: its flag set).
    /// - Release: the key's code arrives again, or its flag is clear on any
    ///   event while held (a missed release).
    /// - Another modifier's code while held is a shortcut.
    public static func modifierInput(keyCode: Int64, flags: UInt64, key: ModifierKey, held: Bool) -> Input? {
        let flagSet = flags & key.flagMask != 0
        if held {
            if !flagSet { return .keyUp }
            if key != .fn, keyCode == key.keyCode { return .keyUp }
            if keyCode != key.keyCode, ModifierKey.allKeyCodes.contains(keyCode) { return .otherKey }
            return nil
        }
        guard flagSet, key == .fn || keyCode == key.keyCode else { return nil }
        let others = flags & ModifierKey.chordFlagMask & ~key.flagMask
        return .keyDown(othersHeld: others != 0)
    }
}
