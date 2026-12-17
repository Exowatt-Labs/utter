import Foundation

/// Any JSON value, used to check config files key by key and for dot-path get/set
/// (`utter config get hotkey.key`, MCP `set_config`). Encodes back to plain JSON.
public enum ConfigValue: Codable, Sendable, Equatable, CustomStringConvertible {
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case object([String: ConfigValue])
    case array([ConfigValue])
    case null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int64.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .double(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let o = try? c.decode([String: ConfigValue].self) { self = .object(o) }
        else if let a = try? c.decode([ConfigValue].self) { self = .array(a) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "not a JSON value") }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .object(let o): try c.encode(o)
        case .array(let a): try c.encode(a)
        case .null: try c.encodeNil()
        }
    }

    /// Plain text for leaves (`right_option`, `300`, `true`), JSON for objects and arrays.
    public var description: String {
        switch self {
        case .bool(let b): return String(b)
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        case .string(let s): return s
        case .null: return "null"
        case .object, .array: return jsonString(pretty: true)
        }
    }

    public func jsonString(pretty: Bool = false) -> String {
        let data = (try? UtterJSON.encoder(pretty: pretty).encode(self)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// Parses JSON text; the error says where the syntax is wrong.
    public static func parse(_ data: Data) throws -> ConfigValue {
        do {
            return try JSONDecoder().decode(ConfigValue.self, from: data)
        } catch let DecodingError.dataCorrupted(ctx) {
            let detail = (ctx.underlyingError as NSError?)?.userInfo[NSDebugDescriptionErrorKey] as? String
            throw UtterError.invalidConfig("not valid JSON: \(detail ?? ctx.debugDescription)")
        }
    }

    var typeName: String {
        switch self {
        case .bool: return "true or false"
        case .int: return "a whole number"
        case .double: return "a number"
        case .string: return "a string"
        case .object: return "an object"
        case .array: return "a list"
        case .null: return "null"
        }
    }
}
