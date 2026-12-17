import Foundation

/// Loads, validates and atomically saves `config.json`.
public enum ConfigStore {
    /// The config at `url`, or the defaults when the file does not exist.
    public static func load(from url: URL = Paths.configFile) throws -> Config {
        guard FileManager.default.fileExists(atPath: url.path) else { return Config() }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw UtterError.invalidConfig("cannot read \(url.path): \(error.localizedDescription)")
        }
        return try decode(data)
    }

    /// Parses a config file: missing keys take their defaults.
    public static func decode(_ data: Data) throws -> Config {
        do {
            return try UtterJSON.decoder().decode(Config.self, from: data)
        } catch {
            throw UtterError.invalidConfig(error.localizedDescription)
        }
    }

    /// Pretty JSON with sorted keys.
    public static func encode(_ config: Config) throws -> Data {
        var data = try UtterJSON.encoder(pretty: true).encode(config)
        data.append(0x0A)
        return data
    }

    /// Writes to a temp file in the same directory (0600) and renames it over `url`.
    public static func save(_ config: Config, to url: URL = Paths.configFile) throws {
        let dir = url.deletingLastPathComponent()
        try Paths.ensureDirectory(dir)
        let data = try encode(config)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw UtterError.io("cannot write \(tmp.path)")
        }
        if rename(tmp.path, url.path) != 0 {
            let err = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: tmp)
            throw UtterError.io("cannot replace \(url.path): \(err)")
        }
    }
}
