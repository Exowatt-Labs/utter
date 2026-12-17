// Paste and focus handling adapted from Parrot (https://github.com/humanitas-labs/parrot),
// TextInjector.swift and FocusSnapshot.swift.
// Copyright (c) 2026 Humanitas Labs. MIT License; see THIRD_PARTY_NOTICES.md.

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import UtterCore

/// The app that had focus when a dictation started.
struct FrontApp: Sendable {
    var bundleId: String?
    var name: String?

    @MainActor static func current() -> FrontApp {
        let app = NSWorkspace.shared.frontmostApplication
        return FrontApp(bundleId: app?.bundleIdentifier, name: app?.localizedName)
    }
}

/// Inserts a transcript at the cursor.
///
/// Paste is the default and works everywhere paste does (terminals and
/// Electron editors included): save every pasteboard item, write the text,
/// post ⌘V, and put the saved items back after `restoreDelayMs` unless
/// something else wrote the clipboard meanwhile. Setting the focused
/// element's `kAXSelectedTextAttribute` is the fallback (and the first
/// choice with `insert.method = "accessibility"`). If neither can run, the
/// text is left on the clipboard. Nothing is ever typed into a secure field.
@MainActor
final class TextInserter {
    enum Outcome: Equatable {
        case pasted
        case accessibility
        /// Left on the clipboard for the user to paste.
        case copied
        /// A secure field has focus; nothing was inserted or copied.
        case secureField
    }

    /// The same location the hardware enters; our own tap is listen-only and
    /// returns every event unchanged.
    private static let postLocation: CGEventTapLocation = .cgSessionEventTap
    private static let messagingTimeout: Float = 0.25

    private let session: PasteboardSession

    init(pasteboard: NSPasteboard = .general) {
        session = PasteboardSession(pasteboard: SystemPasteboard(pasteboard), postPaste: Self.postCommandV)
    }

    /// Whether a password field (or Terminal's Secure Keyboard Entry) has
    /// keyboard input now. No permission needed for the first check; the
    /// focused-element check needs Accessibility and is skipped without it.
    static func secureInputActive() -> Bool {
        if IsSecureEventInputEnabled() { return true }
        guard AXIsProcessTrusted(), let element = focusedElement() else { return false }
        var subrole: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole) == .success,
           (subrole as? String) == (kAXSecureTextFieldSubrole as String) {
            return true
        }
        return false
    }

    func insert(_ text: String, method: String, restoreClipboard: Bool, restoreDelayMs: Int) -> Outcome {
        guard !text.isEmpty else { return .pasted }
        if Self.secureInputActive() { return .secureField }
        let spaced = Spacing.spaced(text, before: Self.textBeforeCursor())
        let restore: TimeInterval? = restoreClipboard ? Double(max(restoreDelayMs, 50)) / 1000 : nil
        let canPost = CGPreflightPostEventAccess()

        if method == "accessibility", Self.setSelectedText(spaced) { return .accessibility }
        if canPost {
            session.paste(spaced, restoreAfter: restore)
            return .pasted
        }
        if method != "accessibility", Self.setSelectedText(spaced) { return .accessibility }
        session.copy(text)
        return .copied
    }

    /// Puts `text` on the clipboard to stay (Recent, History, Copy).
    func copy(_ text: String) {
        session.copy(text)
    }

    private static func postCommandV() {
        // A private source with explicit flags: a nil source would inherit
        // modifiers the user is still holding (the hotkey).
        let source = CGEventSource(stateID: .privateState)
        let v = CGKeyCode(kVK_ANSI_V)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: false) else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: postLocation)
        up.post(tap: postLocation)
    }

    private static func focusedElement() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        // Bounds every AX call, so a hung app cannot stall the main thread.
        AXUIElementSetMessagingTimeout(systemWide, messagingTimeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func setSelectedText(_ text: String) -> Bool {
        guard AXIsProcessTrusted(), let element = focusedElement() else { return false }
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success,
              settable.boolValue else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }

    /// The character before the insertion point, so consecutive dictations
    /// get a space between them. Unknown without Accessibility.
    private static func textBeforeCursor() -> TextBeforeCursor {
        guard AXIsProcessTrusted(), let element = focusedElement() else { return .unknown }
        var rangeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeValue) == .success,
              let rangeValue, CFGetTypeID(rangeValue) == AXValueGetTypeID() else { return .unknown }
        var range = CFRange()
        guard AXValueGetValue(rangeValue as! AXValue, .cfRange, &range), range.location >= 0 else { return .unknown }
        // Terminals report 0 wherever the cursor is; 0 counts as the start
        // only in an empty field.
        if range.location == 0 {
            var count: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &count) == .success,
               (count as? Int) == 0 {
                return .start
            }
            return .unknown
        }
        // Two UTF-16 units, so half an emoji is never read alone.
        let length = min(range.location, 2)
        var before = CFRange(location: range.location - length, length: length)
        var text: CFTypeRef?
        if let query = AXValueCreate(.cfRange, &before),
           AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, query, &text) == .success,
           let character = (text as? String)?.last {
            return .character(character)
        }
        return .unknown
    }
}

/// `PasteboardAccess` over an `NSPasteboard`.
final class SystemPasteboard: PasteboardAccess {
    private let pasteboard: NSPasteboard

    init(_ pasteboard: NSPasteboard) {
        self.pasteboard = pasteboard
    }

    var changeCount: Int { pasteboard.changeCount }

    func snapshot() -> PasteboardSnapshot {
        let items = (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                item.data(forType: type).map { PasteboardRepresentation(type: type.rawValue, data: $0) }
            }
        }
        return PasteboardSnapshot(items: items)
    }

    func restore(_ snapshot: PasteboardSnapshot) {
        pasteboard.clearContents()
        let items = snapshot.items.map { representations -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for r in representations {
                item.setData(r.data, forType: NSPasteboard.PasteboardType(r.type))
            }
            return item
        }
        if !items.isEmpty { pasteboard.writeObjects(items) }
    }

    func write(_ text: String, markers: [String]) {
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        for marker in markers {
            item.setData(Data(), forType: NSPasteboard.PasteboardType(marker))
        }
        pasteboard.writeObjects([item])
    }
}
