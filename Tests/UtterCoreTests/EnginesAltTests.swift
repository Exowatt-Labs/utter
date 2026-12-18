import Foundation
import Testing
@testable import UtterCore

/// Serves canned HTTP responses to a URLSession so engine and cleanup requests run offline. Each
/// test uses its own host, so tests running in parallel never see each other's stubs.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (Int, Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var requests: [String: URLRequest] = [:]

    static func session() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: c)
    }

    static func respond(host: String, _ h: @escaping Handler) { lock.withLock { handlers[host] = h } }
    static func lastRequest(host: String) -> URLRequest? { lock.withLock { requests[host] } }

    override class func canInit(with request: URLRequest) -> Bool {
        lock.withLock { handlers[request.url?.host ?? ""] != nil }
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let host = request.url?.host ?? ""
        let handler = Self.lock.withLock { Self.requests[host] = request; return Self.handlers[host] }
        let (status, body) = handler?(request) ?? (500, Data("no stub".utf8))
        let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// URLProtocol sees a streamed body, not httpBody.
func bodyData(_ req: URLRequest) -> Data? {
    if let b = req.httpBody { return b }
    guard let s = req.httpBodyStream else { return nil }
    s.open(); defer { s.close() }
    var d = Data(), buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let k = s.read(&buf, maxLength: buf.count)
        if k <= 0 { break }
        d.append(buf, count: k)
    }
    return d
}

func openAI(_ baseURL: String, model: String = "m", key: String = "", sendPrompt: Bool = true, timeout: Int = 20,
            session: URLSession = .shared) -> OpenAICompatibleEngine {
    var c = Config.Engine.OpenAI()
    c.baseURL = baseURL; c.model = model; c.apiKeyFile = key; c.sendPrompt = sendPrompt; c.timeoutSeconds = timeout
    return OpenAICompatibleEngine(config: c, session: session)
}

func tempKeyFile(_ contents: String, mode: Int) throws -> String {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("utter-key-\(UUID())")
    try contents.write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    return url.path
}

@Suite struct WAVTests {
    @Test func roundTripPCM16() throws {
        let n = 16_000
        let tone = (0..<n).map { Float(sin(Double($0) * 2 * .pi * 440 / 16_000) * 0.5) }
        let data = AudioBuffer16k(samples: tone).wavData()
        #expect(data.count == 44 + n * 2)
        #expect(String(decoding: data[0..<4], as: UTF8.self) == "RIFF")
        #expect(String(decoding: data[8..<16], as: UTF8.self) == "WAVEfmt ")
        let back = try AudioBuffer16k(wavData: data)
        #expect(back.samples.count == n)
        let maxErr = zip(tone, back.samples).map { abs($0 - $1) }.max()!
        #expect(maxErr < 1.0 / 16_000)                  // within one PCM16 step
    }

    @Test func clipsOutOfRangeSamples() throws {
        let back = try AudioBuffer16k(wavData: AudioBuffer16k(samples: [2, -2, 0]).wavData())
        #expect(abs(back.samples[0] - 32767.0 / 32768) < 1e-6)
        #expect(abs(back.samples[1] + 32767.0 / 32768) < 1e-6)
    }

    @Test func fileReadResamplesAndDownmixes() throws {
        // 44.1 kHz stereo, one second of 440 Hz in the left channel only.
        let rate = 44_100, n = rate
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + n * 4)); d.append(contentsOf: Array("WAVEfmt ".utf8))
        u32(16); u16(1); u16(2); u32(UInt32(rate)); u32(UInt32(rate * 4)); u16(4); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(n * 4))
        for i in 0..<n {
            u16(UInt16(bitPattern: Int16(sin(Double(i) * 2 * .pi * 440 / Double(rate)) * 16_000)))
            u16(0)
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("utter-wav-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("stereo.wav")
        try d.write(to: url)

        for audio in [try AudioBuffer16k(contentsOf: url), try AudioBuffer16k(wavData: d)] {
            #expect(abs(audio.samples.count - 16_000) <= 50)
            let peak = audio.samples.dropFirst(1000).dropLast(1000).map(abs).max()!
            #expect(abs(Double(peak) - 16_000.0 / 32768 / 2) < 0.02)   // averaged with the silent channel
        }
    }

    @Test func rejectsNonWAV() {
        #expect(throws: UtterError.self) { try AudioBuffer16k(wavData: Data("hello world, not audio".utf8)) }
    }
}

@Suite struct OpenAICompatibleEngineTests {
    @Test func multipartRequest() throws {
        let key = try tempKeyFile("sk-test\n", mode: 0o600)
        defer { try? FileManager.default.removeItem(atPath: key) }
        let engine = openAI("https://stt.example.com/v1/", model: "whisper-1", key: key, timeout: 7)
        let audio = AudioBuffer16k(samples: [0, 0.5, -0.5, 0])
        let req = try engine.makeRequest(audio, prompt: PromptHints(terms: ["Widget"], text: "Widget, Gadget."),
                                         boundary: "BOUNDARY")
        #expect(req.url?.absoluteString == "https://stt.example.com/v1/audio/transcriptions")
        #expect(req.httpMethod == "POST")
        #expect(req.timeoutInterval == 7)
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        #expect(req.value(forHTTPHeaderField: "Content-Type") == "multipart/form-data; boundary=BOUNDARY")

        var expected = Data()
        for (name, value) in [("model", "whisper-1"), ("language", "en"), ("response_format", "json"), ("prompt", "Widget, Gadget.")] {
            expected.append(Data("--BOUNDARY\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        expected.append(Data("--BOUNDARY\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        expected.append(audio.wavData())
        expected.append(Data("\r\n--BOUNDARY--\r\n".utf8))
        #expect(req.httpBody == expected)
    }

    @Test func noPromptWhenDisabled() throws {
        let engine = openAI("http://localhost:8080/v1", sendPrompt: false)
        let req = try engine.makeRequest(AudioBuffer16k(samples: [0]), prompt: PromptHints(terms: [], text: "x"), boundary: "B")
        #expect(!String(decoding: req.httpBody!, as: UTF8.self).contains("name=\"prompt\""))
    }

    @Test func keyFileMustBePrivate() throws {
        let open = try tempKeyFile("sk", mode: 0o644)
        defer { try? FileManager.default.removeItem(atPath: open) }
        let err = #expect(throws: OpenAIHTTPError.self) { try APIKey.load(file: open) }
        #expect(err?.localizedDescription.contains("chmod 600") == true)
        let env = [APIKey.environmentVariable: " sk-env "]
        #expect(try APIKey.load(file: "", environment: env) == "sk-env")
        #expect(try APIKey.load(file: "", environment: [:]) == nil)
        // The STT engine lets the environment win; cleanup prefers its own file.
        let good = try tempKeyFile("sk-file", mode: 0o600)
        defer { try? FileManager.default.removeItem(atPath: good) }
        #expect(try APIKey.load(file: good, environment: env) == "sk-env")
        #expect(try APIKey.load(file: good, preferEnvironment: false, environment: env) == "sk-file")
        #expect(try APIKey.load(file: "", preferEnvironment: false, environment: env) == "sk-env")
        #expect(throws: OpenAIHTTPError.self) { try APIKey.load(file: "/nonexistent/utter-key") }
    }

    @Test func configErrors() async {
        await #expect(throws: OpenAIHTTPError.notConfigured("engine.openai.baseURL is empty")) {
            try await openAI("").prepare()
        }
        await #expect(throws: OpenAIHTTPError.notConfigured("engine.openai.baseURL is not an http(s) URL: ftp://x")) {
            try await openAI("ftp://x").prepare()
        }
        await #expect(throws: OpenAIHTTPError.notConfigured("engine.openai.model is empty")) {
            try await openAI("https://x", model: "").prepare()
        }
    }

    @Test func parsesTextAndReportsHTTPErrors() async throws {
        let host = "stt-\(UUID().uuidString.prefix(8)).example.com"
        let engine = openAI("https://\(host)/v1", session: StubURLProtocol.session())
        StubURLProtocol.respond(host: host) { _ in (200, Data(#"{"text": " Hello there. "}"#.utf8)) }
        let text = try await engine.transcribe(AudioBuffer16k(samples: [0, 0]), prompt: PromptHints(terms: [], text: ""))
        #expect(text == "Hello there.")
        let sent = StubURLProtocol.lastRequest(host: host).flatMap(bodyData).map { String(decoding: $0, as: UTF8.self) }
        #expect(sent?.contains("name=\"file\"; filename=\"audio.wav\"") == true)

        StubURLProtocol.respond(host: host) { _ in (401, Data(#"{"error": {"message": "invalid api key"}}"#.utf8)) }
        do {
            _ = try await engine.transcribe(AudioBuffer16k(samples: [0, 0]), prompt: PromptHints(terms: [], text: ""))
            Issue.record("expected an error")
        } catch {
            let msg = error.localizedDescription
            #expect(msg.hasPrefix("HTTP 401"), "\(msg)")
            #expect(msg.contains("invalid api key"), "\(msg)")
        }
    }
}

@Suite struct LLMCleanupTests {
    @Test func lengthGuard() {
        #expect(LLMCleanup.accept(input: "hello world how are you", output: "Hello world, how are you?"))
        #expect(!LLMCleanup.accept(input: "what is the capital of france",
                                   output: "The capital of France is Paris, a city on the Seine."))
        #expect(!LLMCleanup.accept(input: "please write me a long poem about the sea", output: "Sure!"))
        #expect(!LLMCleanup.accept(input: "anything", output: ""))
    }

    @Test func offByDefault() async {
        let out = await LLMCleanup(config: Config.Cleanup()).cleanWithOutcome("hello")
        #expect(out == .init(text: "hello", applied: false, note: "cleanup is off"))
    }

    private func chat(_ content: String) -> Data {
        try! JSONSerialization.data(withJSONObject: ["choices": [["message": ["role": "assistant", "content": content]]]])
    }

    @Test func cleanAppliesFixAndFallsBack() async throws {
        let host = "llm-\(UUID().uuidString.prefix(8)).example.com"
        var config = Config.Cleanup()
        config.enabled = true; config.baseURL = "https://\(host)/v1"; config.model = "small"
        let cleanup = LLMCleanup(config: config, session: StubURLProtocol.session())
        let fixed = chat("Hello world, how are you?")
        StubURLProtocol.respond(host: host) { _ in (200, fixed) }
        var out = await cleanup.cleanWithOutcome("hello world how are you")
        #expect(out == .init(text: "Hello world, how are you?", applied: true, note: nil))

        let req = try #require(StubURLProtocol.lastRequest(host: host))
        #expect(req.url?.path == "/v1/chat/completions")
        let body = try #require(bodyData(req))
        let sent = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try #require(sent["messages"] as? [[String: String]])
        #expect(messages.map { $0["role"] } == ["system", "user"])
        #expect(messages[1]["content"] == "hello world how are you")

        let answer = chat("The capital of France is Paris, which is also its largest city.")
        StubURLProtocol.respond(host: host) { _ in (200, answer) }
        out = await cleanup.cleanWithOutcome("what is the capital of france")
        #expect(out.text == "what is the capital of france")
        #expect(!out.applied)

        StubURLProtocol.respond(host: host) { _ in (500, Data("upstream down".utf8)) }
        out = await cleanup.cleanWithOutcome("hello world")
        #expect(out.text == "hello world")
        #expect(await cleanup.clean("hello world") == "hello world")
        #expect(out.note == "HTTP 500: upstream down")
    }
}

@Suite struct EngineRegistryTests {
    private func scratchModels() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("utter-models-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func listsEnginesWithReadiness() async throws {
        let models = try scratchModels()
        defer { try? FileManager.default.removeItem(at: models) }
        var config = Config()
        config.engine.active = "parakeet"
        let registry = EngineRegistry(config: config, modelsDir: models)
        let infos = await registry.list()
        #expect(infos.map(\.id) == ["phonon", "parakeet", "whisper", "openai"])
        #expect(infos.map(\.active) == [false, true, false, false])
        #expect(infos.map(\.remote) == [false, false, false, true])
        #expect(infos.map(\.status) == ["not downloaded", "not downloaded", "not downloaded", "not configured"])
        #expect(infos.allSatisfy { !$0.ready && !$0.installed })
        #expect(infos[1].model == "parakeet-tdt-0.6b-v3")
        let json = String(decoding: try JSONEncoder().encode(infos[3]), as: UTF8.self)
        #expect(json.contains("\"status\":\"not configured\""))

        await #expect(throws: UtterError.self) { try await registry.engine("nope") }
        await #expect(throws: UtterError.self) { try await registry.download("openai") }
    }

    @Test func swapsConfigOnlyWhenIdle() async throws {
        let host = "reg-\(UUID().uuidString.prefix(8)).example.com"
        // The registry's engines use URLSession.shared, so stub it for this host only.
        URLProtocol.registerClass(StubURLProtocol.self)
        StubURLProtocol.respond(host: host) { req in
            Thread.sleep(forTimeInterval: 0.4)             // keep the request in flight for a moment
            let body = bodyData(req).map { String(decoding: $0, as: UTF8.self) } ?? ""
            let model = body.contains("\r\n\r\nmodel-b\r\n") ? "b" : "a"
            return (200, Data(#"{"text": "from \#(model)"}"#.utf8))
        }
        var config = Config()
        config.engine.active = "openai"
        config.engine.openai.baseURL = "https://\(host)/v1"
        config.engine.openai.model = "model-a"
        let registry = EngineRegistry(config: config)

        // Use the engine handle the way DictationPipeline does; it still goes through the registry.
        let handle = try await registry.engine()
        #expect(handle.id == "openai")
        let first = Task { try await handle.transcribe(AudioBuffer16k(samples: [0]), prompt: .none) }
        try await Task.sleep(nanoseconds: 150_000_000)
        var next = config
        next.engine.openai.model = "model-b"
        await registry.update(config: next)
        #expect(await registry.model(of: "openai") == "model-a")      // busy: change is parked
        #expect(try await first.value == "from a")
        #expect(await registry.model(of: "openai") == "model-b")      // applied once idle
        let r2 = try await registry.transcribe(AudioBuffer16k(samples: [0]), prompt: .none)
        #expect(r2 == .init(text: "from b", engine: "openai", model: "model-b"))
        #expect(try await handle.transcribe(AudioBuffer16k(samples: [0]), prompt: .none) == "from b")
        let info = try #require(await registry.list().first { $0.id == "openai" })
        #expect(info.ready && info.installed && info.status == "ready")
    }
}
