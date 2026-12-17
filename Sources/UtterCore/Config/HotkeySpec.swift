import Foundation

/// A parsed `hotkey.key`: a single modifier key pressed alone, or a chord like `ctrl+opt+space`.
public enum HotkeySpec: Sendable, Equatable, CustomStringConvertible {
    /// One of `HotkeySpec.modifierKeys`, e.g. `right_option`.
    case modifier(String)
    /// At least one modifier plus one key from `HotkeySpec.chordKeys`.
    case chord(modifiers: [Modifier], key: String)

    public enum Modifier: String, Sendable, CaseIterable, Comparable {
        case control, option, command, shift

        /// Written form in config strings.
        public var short: String {
            switch self {
            case .control: return "ctrl"
            case .option: return "opt"
            case .command: return "cmd"
            case .shift: return "shift"
            }
        }

        public static func < (a: Modifier, b: Modifier) -> Bool {
            allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
        }
    }

    public static let modifierKeys = [
        "right_option", "left_option", "right_command", "left_command", "fn",
        "right_control", "left_control", "right_shift", "left_shift",
    ]

    /// Keys a chord can end with. Esc is left out because it cancels a recording.
    public static let chordKeys: [String] =
        "abcdefghijklmnopqrstuvwxyz0123456789".map(String.init)
        + ["space", "return", "tab", "delete", "minus", "equal", "comma", "period", "slash",
           "semicolon", "quote", "backslash", "grave", "left_bracket", "right_bracket",
           "left", "right", "up", "down"]
        + (1...20).map { "f\($0)" }

    private static let modifierAliases: [String: Modifier] = [
        "ctrl": .control, "control": .control,
        "opt": .option, "option": .option, "alt": .option,
        "cmd": .command, "command": .command,
        "shift": .shift,
    ]

    public static func parse(_ text: String) throws -> HotkeySpec {
        let s = text.trimmingCharacters(in: .whitespaces).lowercased()
        if modifierKeys.contains(s) { return .modifier(s) }

        let parts = s.split(separator: "+", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        let help = "use a modifier key alone (\(modifierKeys.joined(separator: ", "))) or a chord like ctrl+opt+space"
        guard parts.count >= 2, let key = parts.last, !key.isEmpty else {
            throw UtterError.invalidConfig("hotkey.key \"\(text)\" is not a hotkey; \(help)")
        }
        var mods = Set<Modifier>()
        for p in parts.dropLast() {
            guard let m = modifierAliases[p] else {
                throw UtterError.invalidConfig("hotkey.key \"\(text)\": \"\(p)\" is not a modifier (ctrl, opt, cmd, shift); \(help)")
            }
            mods.insert(m)
        }
        guard chordKeys.contains(key) else {
            let why = key == "esc" || key == "escape" ? "Esc cancels a recording and can't be the hotkey" : "\"\(key)\" is not a key name"
            throw UtterError.invalidConfig("hotkey.key \"\(text)\": \(why); end the chord with a letter, digit, space, return, tab, an arrow or f1-f20")
        }
        return .chord(modifiers: mods.sorted(), key: key)
    }

    /// Canonical config form: `right_option`, `ctrl+opt+space`.
    public var description: String {
        switch self {
        case .modifier(let k): return k
        case .chord(let mods, let key): return (mods.map(\.short) + [key]).joined(separator: "+")
        }
    }
}
