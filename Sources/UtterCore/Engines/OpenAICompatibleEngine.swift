import Foundation

/// Sends the recording to an OpenAI-compatible `/audio/transcriptions` endpoint (OpenAI, Groq, a
/// self-hosted gateway, whisper.cpp's server, ...). Opt-in: nothing leaves the Mac unless the user
/// picks this engine.
public final class OpenAICompatibleEngine: STTEngine {
    public let id = "openai"
    public let config: Config.Engine.OpenAI
    private let session: URLSession

    public init(config: Config.Engine.OpenAI, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    /// Checks the settings and that the key can be read; makes no network call.
    public func prepare() async throws {
        _ = try endpoint()
        _ = try APIKey.load(file: config.apiKeyFile)
    }

    public func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> String {
        let request = try makeRequest(audio, prompt: prompt)
        let (data, http) = try await OpenAIHTTP.send(request, session: session, timeout: Double(config.timeoutSeconds))
        guard (200..<300).contains(http.statusCode) else {
            throw OpenAIHTTPError.status(http.statusCode, OpenAIHTTP.snippet(data), keyConfigured: hasKey(request))
        }
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            guard let text = obj["text"] as? String else {
                throw OpenAIHTTPError.badResponse("no \"text\" in response: \(OpenAIHTTP.snippet(data))")
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Some servers answer response_format=json with plain text anyway.
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func makeRequest(_ audio: AudioBuffer16k, prompt: PromptHints, boundary: String = MultipartForm.newBoundary()) throws -> URLRequest {
        var req = URLRequest(url: try endpoint())
        req.httpMethod = "POST"
        req.timeoutInterval = TimeInterval(config.timeoutSeconds)
        if let key = try APIKey.load(file: config.apiKeyFile) {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        var form = MultipartForm(boundary: boundary)
        form.add("model", config.model)
        form.add("language", "en")
        form.add("response_format", "json")
        if config.sendPrompt, !prompt.text.isEmpty { form.add("prompt", prompt.text) }
        form.addFile("file", filename: "audio.wav", contentType: "audio/wav", data: audio.wavData())
        req.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        req.httpBody = form.finish()
        return req
    }

    private func endpoint() throws -> URL {
        guard !config.model.isEmpty else { throw OpenAIHTTPError.notConfigured("engine.openai.model is empty") }
        return try OpenAIHTTP.url(config.baseURL, path: "audio/transcriptions", setting: "engine.openai.baseURL")
    }

    private func hasKey(_ r: URLRequest) -> Bool { r.value(forHTTPHeaderField: "Authorization") != nil }
}

/// `multipart/form-data` body, as RFC 7578 and the OpenAI audio API expect.
public struct MultipartForm: Sendable {
    public let boundary: String
    private var body = Data()

    public init(boundary: String = MultipartForm.newBoundary()) { self.boundary = boundary }

    public static func newBoundary() -> String { "utter-\(UUID().uuidString)" }

    public var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    public mutating func add(_ name: String, _ value: String) {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
        body.append(Data(value.utf8))
        body.append(Data("\r\n".utf8))
    }

    public mutating func addFile(_ name: String, filename: String, contentType: String, data: Data) {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\nContent-Type: \(contentType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n".utf8))
    }

    public func finish() -> Data { body + Data("--\(boundary)--\r\n".utf8) }
}

public enum OpenAIHTTPError: Error, LocalizedError, Equatable {
    case notConfigured(String)
    case keyFile(String)
    case status(Int, String, keyConfigured: Bool)
    case timedOut(Double)
    case transport(String)
    case badResponse(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured(let why): return "not configured: \(why)"
        case .keyFile(let why): return why
        case .status(let code, let body, let keyConfigured):
            let hint = (code == 401 || code == 403) && !keyConfigured
                ? " (no API key configured: set apiKeyFile or UTTER_OPENAI_API_KEY)" : ""
            return "HTTP \(code)\(hint): \(body)"
        case .timedOut(let s): return "no response within \(Int(s)) s"
        case .transport(let why): return why
        case .badResponse(let why): return "unexpected response: \(why)"
        }
    }
}

enum OpenAIHTTP {
    static func url(_ base: String, path: String, setting: String) throws -> URL {
        var b = base.trimmingCharacters(in: .whitespaces)
        guard !b.isEmpty else { throw OpenAIHTTPError.notConfigured("\(setting) is empty") }
        while b.hasSuffix("/") { b.removeLast() }
        guard let url = URL(string: "\(b)/\(path)"), let scheme = url.scheme, ["http", "https"].contains(scheme), url.host != nil else {
            throw OpenAIHTTPError.notConfigured("\(setting) is not an http(s) URL: \(base)")
        }
        return url
    }

    static func send(_ request: URLRequest, session: URLSession, timeout: Double) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, resp) = try await session.data(for: request)
            guard let http = resp as? HTTPURLResponse else { throw OpenAIHTTPError.badResponse("not HTTP") }
            return (data, http)
        } catch let e as URLError where e.code == .timedOut {
            throw OpenAIHTTPError.timedOut(timeout)
        } catch let e as URLError {
            throw OpenAIHTTPError.transport("\(request.url?.host ?? "server"): \(e.localizedDescription)")
        }
    }

    /// First 300 characters of a response body, on one line, for error messages.
    static func snippet(_ data: Data) -> String {
        let s = String(decoding: data.prefix(600), as: UTF8.self)
            .replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return s.count > 300 ? String(s.prefix(300)) + "…" : (s.isEmpty ? "(empty body)" : s)
    }
}

/// API keys live in `UTTER_OPENAI_API_KEY` or a 0600 file, never in the Keychain.
public enum APIKey {
    public static let environmentVariable = "UTTER_OPENAI_API_KEY"

    /// The key from `UTTER_OPENAI_API_KEY` or from `file`; nil when neither is set (local servers
    /// often need no key). The STT engine lets the environment win (see `Config.Engine.OpenAI`);
    /// cleanup prefers its own file, since it may talk to a different server.
    public static func load(file: String, preferEnvironment: Bool = true,
                            environment: [String: String] = ProcessInfo.processInfo.environment) throws -> String? {
        let env = environment[environmentVariable]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !env.isEmpty, preferEnvironment || file.isEmpty { return env }
        guard !file.isEmpty else { return nil }
        let path = (file as NSString).expandingTildeInPath
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue else {
            throw OpenAIHTTPError.keyFile("API key file not found: \(path)")
        }
        // Like ssh with private keys: refuse a key others can read.
        if mode & 0o077 != 0 {
            throw OpenAIHTTPError.keyFile(
                "API key file \(path) is readable by others (mode \(String(mode & 0o777, radix: 8))); run: chmod 600 \(path)")
        }
        let key = try String(contentsOfFile: path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw OpenAIHTTPError.keyFile("API key file is empty: \(path)") }
        return key
    }
}
