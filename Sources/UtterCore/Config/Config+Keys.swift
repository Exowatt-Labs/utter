import Foundation

// Parsing, validation and dot-path access for Config.
//
// A config file is checked as a JSON tree against the defaults' tree: every key must exist in the
// defaults and have the same JSON type, so typos fail loudly instead of being ignored. Missing keys
// keep their defaults. The merged tree is then decoded and validated.
extension Config {
    /// Allowed values for string keys that are really enums.
    public static let choices: [String: [String]] = [
        "hotkey.mode": Hotkey.Mode.allCases.map(\.rawValue),
        "engine.active": Engine.ids,
        "insert.method": Insert.Method.allCases.map(\.rawValue),
    ]

    /// Parses config JSON. Unknown keys, wrong types and invalid values are errors.
    public init(json data: Data) throws {
        try self.init(overlaying: try ConfigValue.parse(data), on: Config())
    }

    private init(overlaying user: ConfigValue, on base: Config) throws {
        guard case .object = user else {
            throw UtterError.invalidConfig("the config must be a JSON object, got \(user.typeName)")
        }
        var errors: [String] = []
        let merged = Self.overlay(user, on: base.tree, path: "", errors: &errors)
        guard errors.isEmpty else { throw UtterError.invalidConfig(errors.joined(separator: "; ")) }
        do {
            self = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(merged))
        } catch {
            throw UtterError.invalidConfig(error.localizedDescription)
        }
        try validate()
    }

    /// The config as a JSON tree.
    public var tree: ConfigValue {
        // Encoding plain structs of strings, ints and bools cannot fail.
        let data = try! JSONEncoder().encode(self)
        return try! JSONDecoder().decode(ConfigValue.self, from: data)
    }

    /// Every leaf key in dot form (`hotkey.key`, `engine.whisper.model`, ...), sorted.
    public static var keys: [String] { Config().leaves().map(\.key) }

    /// Every leaf with its value, sorted by key.
    public func leaves() -> [(key: String, value: ConfigValue)] {
        var out: [(String, ConfigValue)] = []
        func walk(_ v: ConfigValue, _ path: String) {
            if case .object(let o) = v {
                for k in o.keys.sorted() { walk(o[k]!, path.isEmpty ? k : "\(path).\(k)") }
            } else {
                out.append((path, v))
            }
        }
        walk(tree, "")
        return out
    }

    /// The value at a dot path (`hotkey.key`, `engine.whisper`); nil or "" is the whole config.
    public func value(at path: String?) throws -> ConfigValue {
        var node = tree
        guard let path, !path.isEmpty else { return node }
        var walked: [String] = []
        for part in path.split(separator: ".", omittingEmptySubsequences: false).map(String.init) {
            guard case .object(let o) = node else {
                throw UtterError.invalidConfig("\(walked.joined(separator: ".")) is a value, not a section; there is no \(path)")
            }
            walked.append(part)
            guard let next = o[part] else {
                throw UtterError.invalidConfig(Self.unknownKey(walked.joined(separator: "."), known: Array(o.keys)))
            }
            node = next
        }
        return node
    }

    /// Sets the value at a dot path, checking type and validity; on error the config is unchanged.
    /// A string is converted to the key's type (`"500"` for a number, `"false"` for a flag, JSON
    /// text for a section), so CLI arguments can be passed through as typed.
    public mutating func set(_ path: String, to value: ConfigValue) throws {
        let current = try self.value(at: path)
        var newValue = value
        if case .string(let s) = value { newValue = try Self.coerce(s, like: current, path: path) }

        var patch = newValue
        for part in path.split(separator: ".").reversed() { patch = .object([String(part): patch]) }
        self = try Config(overlaying: patch, on: self)
    }

    /// `set(path, to: .string(text))`.
    public mutating func set(_ path: String, _ text: String) throws {
        try set(path, to: .string(text))
    }

    /// Throws one error listing every problem.
    public func validate() throws {
        let problems = self.problems()
        if !problems.isEmpty { throw UtterError.invalidConfig(problems.joined(separator: "; ")) }
    }

    /// Human-readable problems, empty when the config is valid.
    public func problems() -> [String] {
        var p: [String] = []
        func range<T: Comparable>(_ key: String, _ v: T, _ r: ClosedRange<T>) {
            if !r.contains(v) { p.append("\(key) must be between \(r.lowerBound) and \(r.upperBound), got \(v)") }
        }
        func url(_ key: String, _ v: String) {
            guard !v.isEmpty else { return }
            if let u = URL(string: v), ["http", "https"].contains(u.scheme?.lowercased() ?? ""), u.host != nil { return }
            p.append("\(key) must be an http(s) URL like https://host/v1, got \"\(v)\"")
        }

        do { _ = try HotkeySpec.parse(hotkey.key) } catch UtterError.invalidConfig(let m) { p.append(m) } catch { p.append("\(error)") }
        range("hotkey.holdThresholdMs", hotkey.holdThresholdMs, 50...5000)

        if !Engine.ids.contains(engine.active) {
            p.append("engine.active must be one of \(Engine.ids.joined(separator: ", ")), got \"\(engine.active)\"")
        }
        if engine.whisper.model.trimmingCharacters(in: .whitespaces).isEmpty { p.append("engine.whisper.model is empty") }
        if engine.whisper.language.trimmingCharacters(in: .whitespaces).isEmpty { p.append("engine.whisper.language is empty (use \"en\")") }
        range("engine.whisper.promptMaxTerms", engine.whisper.promptMaxTerms, 0...1000)
        url("engine.openai.baseURL", engine.openai.baseURL)
        range("engine.openai.timeoutSeconds", engine.openai.timeoutSeconds, 1...600)
        if engine.active == "openai" {
            if engine.openai.baseURL.isEmpty { p.append("engine.active is openai but engine.openai.baseURL is empty") }
            if engine.openai.model.isEmpty { p.append("engine.active is openai but engine.openai.model is empty") }
        }

        url("cleanup.baseURL", cleanup.baseURL)
        if cleanup.enabled {
            if cleanup.baseURL.isEmpty { p.append("cleanup.enabled is true but cleanup.baseURL is empty") }
            if cleanup.model.isEmpty { p.append("cleanup.enabled is true but cleanup.model is empty") }
        }

        range("insert.restoreDelayMs", insert.restoreDelayMs, 0...10_000)
        range("live.intervalMs", live.intervalMs, 50...5000)

        let dbURL = history.databaseURL.trimmingCharacters(in: .whitespaces)
        if dbURL.isEmpty || dbURL == "managed" {
            // Utter's own server
        } else if let u = URLComponents(string: dbURL), ["postgres", "postgresql"].contains(u.scheme ?? ""), !(u.host ?? "").isEmpty {
            // ok
        } else {
            p.append("history.databaseURL must be empty (Utter's own Postgres) or look like postgres://localhost:5432/utter, got \"\(history.databaseURL)\"")
        }
        range("history.retentionDays", history.retentionDays, 1...36_500)
        if history.maxBytes < 1_048_576 { p.append("history.maxBytes must be at least 1048576 (1 MiB), got \(history.maxBytes)") }
        return p
    }

    // MARK: - Helpers

    static func overlay(_ user: ConfigValue, on base: ConfigValue, path: String, errors: inout [String]) -> ConfigValue {
        switch (user, base) {
        case (.object(let u), .object(let b)):
            var out = b
            for key in u.keys.sorted() {
                let p = path.isEmpty ? key : "\(path).\(key)"
                guard let bv = b[key] else {
                    errors.append(unknownKey(p, known: Array(b.keys)))
                    continue
                }
                out[key] = overlay(u[key]!, on: bv, path: p, errors: &errors)
            }
            return .object(out)
        case (_, .object):
            errors.append("\(path) must be an object (a section), got \(user.typeName)")
            return base
        case (.string(let s), .string):
            if let allowed = choices[path], !allowed.contains(s) {
                errors.append("\(path) must be one of \(allowed.joined(separator: ", ")), got \"\(s)\"")
                return base
            }
            return user
        case (.bool, .bool), (.int, .int):
            return user
        default:
            errors.append("\(path) must be \(base.typeName), got \(user.jsonString())")
            return base
        }
    }

    static func coerce(_ s: String, like current: ConfigValue, path: String) throws -> ConfigValue {
        let t = s.trimmingCharacters(in: .whitespaces)
        switch current {
        case .string:
            return .string(s)
        case .bool:
            switch t.lowercased() {
            case "true", "yes", "on", "1": return .bool(true)
            case "false", "no", "off", "0": return .bool(false)
            default: throw UtterError.invalidConfig("\(path) must be true or false, got \"\(s)\"")
            }
        case .int:
            guard let i = Int64(t.replacingOccurrences(of: "_", with: "")) else {
                throw UtterError.invalidConfig("\(path) must be a whole number, got \"\(s)\"")
            }
            return .int(i)
        default:
            return try ConfigValue.parse(Data(s.utf8))
        }
    }

    static func unknownKey(_ path: String, known: [String]) -> String {
        let name = path.split(separator: ".").last.map(String.init) ?? path
        let parent = path.contains(".") ? String(path[..<path.lastIndex(of: ".")!]) + "." : ""
        if let close = known.min(by: { distance($0.lowercased(), name.lowercased()) < distance($1.lowercased(), name.lowercased()) }),
           distance(close.lowercased(), name.lowercased()) <= 2 {
            return "unknown key \"\(path)\" (did you mean \"\(parent)\(close)\"?)"
        }
        return "unknown key \"\(path)\"; valid keys here: \(known.sorted().map { parent + $0 }.joined(separator: ", "))"
    }

    /// Levenshtein distance, for "did you mean" hints.
    private static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var prev = row[0]
            row[0] = i
            for j in 1...b.count {
                let cur = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, prev + (a[i - 1] == b[j - 1] ? 0 : 1))
                prev = cur
            }
        }
        return row[b.count]
    }
}
