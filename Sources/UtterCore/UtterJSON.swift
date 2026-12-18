import Foundation

/// One JSON style for everything Utter writes (spool, dictionary mirror, control socket, CLI
/// `--json`): ISO 8601 dates with milliseconds, so a Transcript survives a round trip intact.
public enum UtterJSON {
    /// `timeZone` writes dates with that zone's offset instead of `Z` (exports people read: US Eastern).
    public static func encoder(pretty: Bool = false, timeZone: TimeZone? = nil) -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(timeZone.map { format(date, in: $0) } ?? format(date))
        }
        return e
    }

    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let s = try c.decode(String.self)
            if let date = try? withFractions.parse(s) { return date }
            if let date = try? Date.ISO8601FormatStyle().parse(s) { return date }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "expected an ISO 8601 date, got \(s)")
        }
        return d
    }

    private static let withFractions = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    /// `2026-12-17T23:05:09.123Z`. Rounds to the nearest millisecond; the system formatter
    /// truncates, which turns 0.123 (stored as 0.12299...) into .122.
    public static func format(_ date: Date) -> String {
        let ms = Int64((date.timeIntervalSince1970 * 1000).rounded())
        let secs = ms >= 0 ? ms / 1000 : (ms - 999) / 1000
        let base = Date(timeIntervalSince1970: Double(secs)).formatted(Date.ISO8601FormatStyle())
        return base.dropLast() + String(format: ".%03dZ", Int(ms - secs * 1000))
    }

    /// `2026-12-17T18:05:09.123-05:00`: the same instant as `format`, written in `zone` with its offset.
    public static func format(_ date: Date, in zone: TimeZone) -> String {
        let ms = Int64((date.timeIntervalSince1970 * 1000).rounded())
        let secs = ms >= 0 ? ms / 1000 : (ms - 999) / 1000
        let whole = Date(timeIntervalSince1970: Double(secs))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: whole)
        let offset = zone.secondsFromGMT(for: whole)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03d%@%02d:%02d",
                      c.year!, c.month!, c.day!, c.hour!, c.minute!, c.second!, Int(ms - secs * 1000),
                      offset < 0 ? "-" : "+", abs(offset) / 3600, abs(offset) % 3600 / 60)
    }
}

extension Date {
    /// This date on the millisecond grid. Utter stores times with millisecond precision (JSON) or
    /// better (Postgres), so values made with this survive any round trip bit for bit: rounding is
    /// idempotent for anything within a few ulps of a grid point.
    public func roundedToMilliseconds() -> Date {
        Date(timeIntervalSinceReferenceDate: (timeIntervalSinceReferenceDate * 1000).rounded() / 1000)
    }
}
