import CWhisper
import Foundation

/// On-device Whisper through whisper.cpp (Metal on Apple Silicon). The model loads on first use and
/// stays in memory, so only the first dictation after launch pays for it.
public final class WhisperEngine: STTEngine, @unchecked Sendable {
    public let id = "whisper"
    public let config: Config.Engine.Whisper
    public let modelURL: URL
    public let threads: Int

    // A whisper.cpp context is not thread-safe, so every use of `ctx` happens on this queue. It also
    // keeps the blocking decode off Swift's cooperative thread pool.
    private let queue = DispatchQueue(label: "utter.whisper", qos: .userInitiated)
    private var ctx: OpaquePointer?

    public init(config: Config.Engine.Whisper, modelURL: URL, threads: Int = WhisperEngine.performanceCores) {
        self.config = config
        self.modelURL = modelURL
        self.threads = max(1, threads)
        Self.quietLogs()
    }

    deinit {
        Self.live.remove(self)
        if let ctx { whisper_free(ctx) }
    }

    /// Loads the model and decodes one second of silence, so the first real dictation does not pay
    /// for Metal pipeline compilation. Cheap when already loaded.
    public func prepare() async throws {
        _ = try await onQueue { try self.decode([Float](repeating: 0, count: AudioBuffer16k.sampleRate), prompt: "") }
    }

    public func transcribe(_ audio: AudioBuffer16k, prompt: PromptHints) async throws -> String {
        let text = config.usePrompt ? prompt.text : ""
        return try await onQueue { try self.decode(audio.samples, prompt: text) }
    }

    public var isLoaded: Bool { queue.sync { ctx != nil } }

    /// Frees the model (about 1.6 GB for large-v3-turbo). The next transcription loads it again.
    public func unload() {
        queue.sync {
            if let ctx { whisper_free(ctx) }
            ctx = nil
        }
    }

    /// whisper.cpp's version, e.g. "1.9.6".
    public static var libraryVersion: String { String(cString: whisper_version()) }

    /// Performance cores on Apple Silicon (adding efficiency cores slows whisper down), else all cores.
    public static var performanceCores: Int {
        var n: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &n, &size, nil, 0) == 0, n > 0 { return Int(n) }
        return ProcessInfo.processInfo.activeProcessorCount
    }

    // MARK: - on the queue

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async { cont.resume(with: Result { try work() }) }
        }
    }

    private func load() throws -> OpaquePointer {
        if let ctx { return ctx }
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw UtterError.engineUnavailable(
                "Whisper model \(config.model) is not installed at \(modelURL.path); run `utter engine download`")
        }
        var cp = whisper_context_default_params()
        cp.use_gpu = true
        cp.flash_attn = true
        guard let c = whisper_init_from_file_with_params(modelURL.path, cp) else {
            throw UtterError.engineUnavailable("cannot load the Whisper model at \(modelURL.path)")
        }
        ctx = c
        Self.live.add(self)
        return c
    }

    private func decode(_ samples: [Float], prompt: String) throws -> String {
        let ctx = try load()
        if samples.isEmpty { return "" }
        var p = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        p.n_threads = Int32(threads)
        p.translate = false
        p.no_context = true
        p.no_timestamps = true
        p.single_segment = false
        p.print_special = false
        p.print_progress = false
        p.print_realtime = false
        p.print_timestamps = false
        let rc: Int32 = config.language.withCString { lang in
            prompt.withCString { pr in
                p.language = lang
                p.initial_prompt = prompt.isEmpty ? nil : pr
                return samples.withUnsafeBufferPointer { whisper_full(ctx, p, $0.baseAddress, Int32($0.count)) }
            }
        }
        guard rc == 0 else { throw UtterError.engineUnavailable("whisper.cpp failed to transcribe (code \(rc))") }
        var text = ""
        for i in 0..<whisper_full_n_segments(ctx) {
            if let s = whisper_full_get_segment_text(ctx, i) { text += String(cString: s) }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // whisper.cpp and ggml log every load step to stderr; keep errors only (the CLI prints JSON).
    private static let quietLogsOnce: Void = {
        whisper_log_set({ level, text, _ in
            if level == GGML_LOG_LEVEL_ERROR, let text { fputs(text, stderr) }
        }, nil)
    }()

    private static func quietLogs() { _ = quietLogsOnce }

    // ggml asserts in a C++ static destructor when a Metal buffer is still alive at exit, which turns
    // every quit into a crash. So loaded models are freed by an atexit hook registered after the first
    // load: hooks run in reverse order of registration, so ours runs before ggml's destructor.
    private static let live = LiveEngines()

    private final class LiveEngines: @unchecked Sendable {
        private let lock = NSLock()
        private var engines: [ObjectIdentifier: @Sendable () -> Void] = [:]
        private var hooked = false

        func add(_ e: WhisperEngine) {
            lock.lock()
            defer { lock.unlock() }
            engines[ObjectIdentifier(e)] = { [weak e] in e?.unload() }
            if !hooked {
                hooked = true
                atexit { WhisperEngine.live.unloadAll() }
            }
        }

        func remove(_ e: WhisperEngine) {
            lock.lock()
            engines[ObjectIdentifier(e)] = nil
            lock.unlock()
        }

        func unloadAll() {
            lock.lock()
            let all = Array(engines.values)
            lock.unlock()
            all.forEach { $0() }
        }
    }
}
