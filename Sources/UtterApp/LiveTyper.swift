import AppKit
import ApplicationServices
import Carbon.HIToolbox
import UtterCore

/// Types a live dictation into the focused app as its words are committed: keyboard events
/// carrying the text (`CGEventKeyboardSetUnicodeString`, at most 20 UTF-16 units each), so the
/// clipboard is never touched. Never types into a secure field.
///
/// Typing turns itself off for the rest of the dictation when events cannot be posted or a secure
/// field has focus; the caller then inserts the whole text at key-up the usual way.
@MainActor
final class LiveTyper {
    private var text: LiveTypingText?
    private var app: pid_t?
    private var element: AXUIElement?
    private var appChanged = false
    private var cancelled = false
    /// Why typing stopped, if it did.
    private(set) var off: Off?
    /// Pieces typed and when the last character went out (`systemUptime`).
    private(set) var pieces = 0
    private(set) var lastTyped: TimeInterval?

    enum Off: Equatable { case cannotPost, secureField }

    /// Whether everything committed so far went into the field.
    var isTyping: Bool { off == nil && !cancelled }
    var typedCount: Int { text?.typed.count ?? 0 }

    func type(_ commit: LiveTranscriber.Commit) {
        guard isTyping else { return }
        if text == nil {
            // The first piece: check once, read the spacing and focus to compare against later.
            guard CGPreflightPostEventAccess() else { off = .cannotPost; return }
            if TextInserter.secureInputActive() { off = .secureField; return }
            text = LiveTypingText(before: TextInserter.textBeforeCursor())
            app = NSWorkspace.shared.frontmostApplication?.processIdentifier
            element = TextInserter.focusedElement()
        } else if IsSecureEventInputEnabled() {
            off = .secureField
            return
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != app { appChanged = true }
        guard let delta = text?.delta(text: commit.text, separator: commit.separator), !delta.isEmpty else { return }
        Self.post(delta)
        pieces += 1
        lastTyped = ProcessInfo.processInfo.systemUptime
    }

    /// The trailing space after the last piece, so the next dictation follows on.
    func close() {
        guard isTyping, let tail = text?.closing(), !tail.isEmpty else { return }
        Self.post(tail)
        lastTyped = ProcessInfo.processInfo.systemUptime
    }

    /// Esc: stops typing and deletes what was typed, but only while the app and the field it went
    /// into still have focus. Returns the backspaces sent.
    @discardableResult
    func cancel() -> Int {
        guard !cancelled else { return 0 }
        cancelled = true
        guard let text, off == nil else { return 0 }
        let sameApp = !appChanged && NSWorkspace.shared.frontmostApplication?.processIdentifier == app
        var sameElement: Bool?
        if let element, let now = TextInserter.focusedElement() { sameElement = CFEqual(element, now) }
        let n = LiveTyping.backspacesOnCancel(typed: text.backspaces, sameApp: sameApp, sameElement: sameElement)
        if n > 0 { Self.backspace(n) }
        return n
    }

    // MARK: - Events

    /// A private source with no flags: a nil source would inherit the modifiers the user is still
    /// holding (the hotkey).
    private static let source: CGEventSource? = {
        let s = CGEventSource(stateID: .privateState)
        s?.userData = marker
        return s
    }()

    /// Marks the keystrokes Utter types, so its own hotkey tap does not take them for the user
    /// pressing another key while holding the hotkey (which cancels a dictation).
    static let marker: Int64 = 0x5554_5452 // 'UTTR'

    private static func post(_ down: CGEvent, _ up: CGEvent) {
        for e in [down, up] {
            e.flags = []
            e.setIntegerValueField(.eventSourceUserData, value: marker)
            e.post(tap: .cgSessionEventTap)
        }
    }

    static func post(_ string: String) {
        for chunk in LiveText.keyChunks(string) {
            var units = Array(chunk.utf16)
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { return }
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            post(down, up)
        }
    }

    static func backspace(_ count: Int) {
        let key = CGKeyCode(kVK_Delete)
        for _ in 0..<count {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else { return }
            post(down, up)
        }
    }
}
