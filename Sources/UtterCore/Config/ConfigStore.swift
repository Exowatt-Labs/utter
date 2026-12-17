import Foundation

/// Loads, validates and atomically saves `config.json`.
public enum ConfigStore {
    /// The config at `url`, or the defaults when the file does not exist.
    public static func load(from url: URL = Paths.configFile) throws -> Config {
        guard let data = try read(url) else { return Config() }
        return try decode(data, file: url)
    }

    /// Parses config JSON: missing keys take defaults; unknown keys, wrong types and invalid
    /// values are errors that name the key.
    public static func decode(_ data: Data, file: URL? = nil) throws -> Config {
        do {
            return try Config(json: data)
        } catch UtterError.invalidConfig(let msg) where file != nil {
            throw UtterError.invalidConfig("\(file!.path): \(msg)")
        }
    }

    /// Pretty JSON with sorted keys and a trailing newline.
    public static func encode(_ config: Config) throws -> Data {
        var data = try UtterJSON.encoder(pretty: true).encode(config)
        data.append(0x0A)
        return data
    }

    /// Validates, then writes a temp file in the same directory (0600) and renames it over `url`,
    /// so readers never see a half-written file. The directory is created with mode 0700.
    public static func save(_ config: Config, to url: URL = Paths.configFile) throws {
        try config.validate()
        let dir = url.deletingLastPathComponent()
        try Paths.ensureDirectory(dir)
        let data = try encode(config)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw UtterError.io("cannot write \(tmp.path): \(String(cString: strerror(errno)))")
        }
        if rename(tmp.path, url.path) != 0 {
            let err = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: tmp)
            throw UtterError.io("cannot replace \(url.path): \(err)")
        }
    }

    /// Load, change, validate, save. Returns the saved config.
    @discardableResult
    public static func update(at url: URL = Paths.configFile, _ change: (inout Config) throws -> Void) throws -> Config {
        var config = try load(from: url)
        try change(&config)
        try save(config, to: url)
        return config
    }

    /// Writes the defaults if there is no config file yet (first launch).
    public static func createIfMissing(at url: URL = Paths.configFile) throws {
        if !FileManager.default.fileExists(atPath: url.path) { try save(Config(), to: url) }
    }

    static func read(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            throw UtterError.io("cannot read \(url.path): \(error.localizedDescription)")
        }
    }
}
