import Foundation

/// Where Utter keeps its files.
///
/// - `~/.config/utter/config.json`: settings (hand-editable, watched by the app)
/// - `~/Library/Application Support/Utter/`: models, spool, dictionary mirror, control socket
///
/// Set `UTTER_HOME` to move everything under one directory (tests, CI, a second instance):
/// config goes to `$UTTER_HOME/config`, the rest to `$UTTER_HOME/support`.
public enum Paths {
    public static var home: URL {
        FileManager.default.homeDirectoryForCurrentUser
    }

    private static var override: URL? {
        guard let dir = ProcessInfo.processInfo.environment["UTTER_HOME"], !dir.isEmpty else { return nil }
        return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// `~/Library/Application Support/Utter`
    public static var appSupport: URL {
        if let o = override { return o.appendingPathComponent("support", isDirectory: true) }
        return home.appendingPathComponent("Library/Application Support/Utter", isDirectory: true)
    }

    /// `~/.config/utter`
    public static var configDir: URL {
        if let o = override { return o.appendingPathComponent("config", isDirectory: true) }
        return home.appendingPathComponent(".config/utter", isDirectory: true)
    }

    public static var configFile: URL { configDir.appendingPathComponent("config.json") }
    public static var modelsDir: URL { appSupport.appendingPathComponent("Models", isDirectory: true) }
    public static var spoolFile: URL { appSupport.appendingPathComponent("spool.jsonl") }
    public static var dictionaryMirror: URL { appSupport.appendingPathComponent("dictionary.json") }
    public static var controlSocket: URL { appSupport.appendingPathComponent("control.sock") }

    /// Creates `url` (and parents) with mode 0700, and tightens it to 0700 if it already exists.
    public static func ensureDirectory(_ url: URL) throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        } catch {
            throw UtterError.io("cannot create \(url.path): \(error.localizedDescription)")
        }
    }

    /// Creates every Utter directory (0700).
    public static func ensureAll() throws {
        for dir in [appSupport, configDir, modelsDir] { try ensureDirectory(dir) }
    }
}
