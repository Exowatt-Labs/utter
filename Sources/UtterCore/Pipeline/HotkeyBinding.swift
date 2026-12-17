import Foundation

/// What `hotkey.key` in the config names: one modifier key pressed on its own
/// (`right_option`), or a chord (`ctrl+opt+space`). Pure, so the CLI can
/// validate a value and the app can bind it without sharing AppKit.
public enum HotkeyBinding: Equatable, Hashable, Sendable {
    case modifier(ModifierKey)
    case chord(Chord)

    public struct Chord: Equatable, Hashable, Sendable {
        /// macOS virtual key code (kVK_*), the key pressed with the modifiers.
        public var keyCode: UInt32
        public var modifiers: ChordModifiers

        public init(keyCode: UInt32, modifiers: ChordModifiers) {
            self.keyCode = keyCode
            self.modifiers = modifiers
        }
    }

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case empty
        case unknownKey(String)
        case needsModifier(String)
        case reserved(String)

        public var description: String {
            switch self {
            case .empty: return "hotkey is empty"
            case .unknownKey(let k): return "unknown key \"\(k)\""
            case .needsModifier(let k): return "\"\(k)\" needs a modifier (ctrl, opt, cmd or shift), or use a modifier key on its own"
            case .reserved(let k): return "\"\(k)\" is reserved (Esc cancels a dictation)"
            }
        }
    }

    /// Parses a config value. Case and spaces are ignored; `-` also works as
    /// the separator for modifier names written with a dash (`right-option`).
    public init(parsing raw: String) throws {
        let text = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard !text.isEmpty else { throw ParseError.empty }
        if let key = ModifierKey(name: text) {
            self = .modifier(key)
            return
        }
        // "+" splits a chord; a trailing "+" means the plus key is not
        // supported, which is fine: it is "=" with shift on US layouts.
        let parts = text.split(separator: "+", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        var modifiers: ChordModifiers = []
        for part in parts.dropLast() {
            guard let m = ChordModifiers(name: part) else { throw ParseError.unknownKey(part) }
            modifiers.insert(m)
        }
        let last = parts.last ?? ""
        guard let code = KeyCodes.code(for: last) else { throw ParseError.unknownKey(last) }
        if code == KeyCodes.escape { throw ParseError.reserved(last) }
        if modifiers.isEmpty, !KeyCodes.isFunctionKey(code) { throw ParseError.needsModifier(last) }
        self = .chord(Chord(keyCode: code, modifiers: modifiers))
    }

    /// The canonical config string: `right_option`, `ctrl+opt+space`.
    public var configString: String {
        switch self {
        case .modifier(let key):
            return key.rawValue
        case .chord(let chord):
            return (chord.modifiers.names + [KeyCodes.name(for: chord.keyCode)]).joined(separator: "+")
        }
    }

    /// How the menu and Settings show it: "Right ⌥", "⌃⌥Space".
    public var displayName: String {
        switch self {
        case .modifier(let key):
            return key.displayName
        case .chord(let chord):
            return chord.modifiers.symbols + KeyCodes.displayName(for: chord.keyCode)
        }
    }
}

/// The modifier keys that can be the hotkey on their own. The raw value is
/// the config name.
public enum ModifierKey: String, CaseIterable, Sendable {
    case rightOption = "right_option"
    case leftOption = "left_option"
    case rightCommand = "right_command"
    case leftCommand = "left_command"
    case rightControl = "right_control"
    case leftControl = "left_control"
    case rightShift = "right_shift"
    case leftShift = "left_shift"
    case fn

    init?(name: String) {
        let normalized = name.replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_")
        let aliases: [String: ModifierKey] = [
            "right_opt": .rightOption, "right_alt": .rightOption,
            "left_opt": .leftOption, "left_alt": .leftOption,
            "right_cmd": .rightCommand, "left_cmd": .leftCommand,
            "right_ctrl": .rightControl, "left_ctrl": .leftControl,
            "globe": .fn,
        ]
        if let key = ModifierKey(rawValue: normalized) ?? aliases[normalized] {
            self = key
        } else {
            return nil
        }
    }

    /// The virtual key code a `flagsChanged` event carries for this key.
    public var keyCode: Int64 {
        switch self {
        case .rightOption: return 61
        case .leftOption: return 58
        case .rightCommand: return 54
        case .leftCommand: return 55
        case .rightControl: return 62
        case .leftControl: return 59
        case .rightShift: return 60
        case .leftShift: return 56
        case .fn: return 63
        }
    }

    /// The device-independent `CGEventFlags` bit for this key. Left and right
    /// share one bit, which is why presses are matched by key code.
    public var flagMask: UInt64 {
        switch self {
        case .rightOption, .leftOption: return 0x80000      // maskAlternate
        case .rightCommand, .leftCommand: return 0x100000   // maskCommand
        case .rightControl, .leftControl: return 0x40000    // maskControl
        case .rightShift, .leftShift: return 0x20000        // maskShift
        case .fn: return 0x800000                           // maskSecondaryFn
        }
    }

    /// The modifier key for a `flagsChanged` key code, if it is one.
    public init?(keyCode: Int64) {
        guard let key = ModifierKey.allCases.first(where: { $0.keyCode == keyCode }) else { return nil }
        self = key
    }

    public var displayName: String {
        switch self {
        case .rightOption: return "Right ⌥"
        case .leftOption: return "Left ⌥"
        case .rightCommand: return "Right ⌘"
        case .leftCommand: return "Left ⌘"
        case .rightControl: return "Right ⌃"
        case .leftControl: return "Left ⌃"
        case .rightShift: return "Right ⇧"
        case .leftShift: return "Left ⇧"
        case .fn: return "fn"
        }
    }

    /// Every key code that is a modifier (both sides of ⌘ ⇧ ⌥ ⌃, and fn).
    public static let allKeyCodes: Set<Int64> = Set(allCases.map(\.keyCode))
    /// The flag bits of ⇧ ⌃ ⌥ ⌘ (not fn, which arrow keys set on laptops).
    public static let chordFlagMask: UInt64 = 0x20000 | 0x40000 | 0x80000 | 0x100000
}

/// Modifiers of a chord hotkey.
public struct ChordModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let control = ChordModifiers(rawValue: 1 << 0)
    public static let option = ChordModifiers(rawValue: 1 << 1)
    public static let shift = ChordModifiers(rawValue: 1 << 2)
    public static let command = ChordModifiers(rawValue: 1 << 3)

    init?(name: String) {
        switch name {
        case "ctrl", "control", "⌃": self = .control
        case "opt", "option", "alt", "⌥": self = .option
        case "shift", "⇧": self = .shift
        case "cmd", "command", "⌘": self = .command
        default: return nil
        }
    }

    /// Canonical order, as macOS draws shortcuts: ⌃ ⌥ ⇧ ⌘.
    private static let ordered: [(ChordModifiers, String, String)] = [
        (.control, "ctrl", "⌃"), (.option, "opt", "⌥"), (.shift, "shift", "⇧"), (.command, "cmd", "⌘"),
    ]

    var names: [String] { Self.ordered.filter { contains($0.0) }.map(\.1) }
    var symbols: String { Self.ordered.filter { contains($0.0) }.map(\.2).joined() }

    /// Carbon `RegisterEventHotKey` modifier bits (cmdKey, shiftKey, optionKey, controlKey).
    public var carbonFlags: UInt32 {
        var flags: UInt32 = 0
        if contains(.command) { flags |= 1 << 8 }
        if contains(.shift) { flags |= 1 << 9 }
        if contains(.option) { flags |= 1 << 11 }
        if contains(.control) { flags |= 1 << 12 }
        return flags
    }

    /// From `CGEventFlags` / `NSEvent.ModifierFlags` raw bits (same layout).
    public init(eventFlags: UInt64) {
        var m: ChordModifiers = []
        if eventFlags & 0x40000 != 0 { m.insert(.control) }
        if eventFlags & 0x80000 != 0 { m.insert(.option) }
        if eventFlags & 0x20000 != 0 { m.insert(.shift) }
        if eventFlags & 0x100000 != 0 { m.insert(.command) }
        self = m
    }
}

/// US-layout names for macOS virtual key codes (kVK_*). Chords are bound by
/// key code, so on other layouts the name is the key's US position.
public enum KeyCodes {
    public static let escape: UInt32 = 53

    private static let table: [(String, UInt32, String)] = {
        var rows: [(String, UInt32, String)] = []
        let letters: [(String, UInt32)] = [
            ("a", 0), ("s", 1), ("d", 2), ("f", 3), ("h", 4), ("g", 5), ("z", 6), ("x", 7), ("c", 8), ("v", 9),
            ("b", 11), ("q", 12), ("w", 13), ("e", 14), ("r", 15), ("y", 16), ("t", 17), ("o", 31), ("u", 32),
            ("i", 34), ("p", 35), ("l", 37), ("j", 38), ("k", 40), ("n", 45), ("m", 46),
        ]
        rows += letters.map { ($0.0, $0.1, $0.0.uppercased()) }
        let digits: [(String, UInt32)] = [
            ("1", 18), ("2", 19), ("3", 20), ("4", 21), ("6", 22), ("5", 23), ("9", 25), ("7", 26), ("8", 28), ("0", 29),
        ]
        rows += digits.map { ($0.0, $0.1, $0.0) }
        rows += [
            ("=", 24, "="), ("-", 27, "-"), ("]", 30, "]"), ("[", 33, "["), ("'", 39, "'"), (";", 41, ";"),
            ("\\", 42, "\\"), (",", 43, ","), ("/", 44, "/"), (".", 47, "."), ("`", 50, "`"),
            ("space", 49, "Space"), ("return", 36, "↩"), ("tab", 48, "⇥"), ("delete", 51, "⌫"),
            ("escape", 53, "⎋"), ("left", 123, "←"), ("right", 124, "→"), ("down", 125, "↓"), ("up", 126, "↑"),
            ("home", 115, "↖"), ("end", 119, "↘"), ("pageup", 116, "⇞"), ("pagedown", 121, "⇟"),
            ("forwarddelete", 117, "⌦"),
        ]
        let fkeys: [UInt32] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
        for (i, code) in fkeys.enumerated() {
            rows.append(("f\(i + 1)", code, "F\(i + 1)"))
        }
        return rows
    }()

    private static let aliases: [String: String] = [
        "enter": "return", "esc": "escape", "spacebar": "space", "backspace": "delete",
        "minus": "-", "equal": "=", "comma": ",", "period": ".", "slash": "/", "backslash": "\\",
        "semicolon": ";", "quote": "'", "grave": "`", "leftbracket": "[", "rightbracket": "]",
    ]

    public static func code(for name: String) -> UInt32? {
        let key = aliases[name] ?? name
        if let row = table.first(where: { $0.0 == key }) { return row.1 }
        // Keys without a name (keypad, media) round-trip as "key<code>".
        if key.hasPrefix("key"), let code = UInt32(key.dropFirst(3)), code < 128 { return code }
        return nil
    }

    public static func name(for code: UInt32) -> String {
        table.first(where: { $0.1 == code })?.0 ?? "key\(code)"
    }

    public static func displayName(for code: UInt32) -> String {
        table.first(where: { $0.1 == code })?.2 ?? "Key \(code)"
    }

    /// F1–F20 may be bound without a modifier; nothing types them.
    public static func isFunctionKey(_ code: UInt32) -> Bool {
        name(for: code).first == "f" && name(for: code).count > 1 && name(for: code).dropFirst().allSatisfy(\.isNumber)
    }
}
