import AppKit
import Carbon.HIToolbox
import AVFoundation
import UtterCore

/// The history target for the pipeline. A change of `history.*` settings
/// swaps in a new `HistoryService`, so the pipeline holds this instead.
actor LiveHistory: TranscriptRecorder {
    private var service: HistoryService

    init(_ service: HistoryService) {
        self.service = service
    }

    func set(_ service: HistoryService) {
        self.service = service
    }

    func record(_ transcript: Transcript) async -> PersistOutcome {
        await service.record(transcript)
    }
}

/// Where the pipeline reads the dictionary from; the Postgres store is set
/// once connected.
final class DictionarySource: @unchecked Sendable {
    private let lock = NSLock()
    private var _store: DictionaryStore?
    var store: DictionaryStore? {
        get { lock.withLock { _store } }
        set { lock.withLock { _store = newValue } }
    }

    func load() async -> [DictionaryTerm] {
        await DictationPipeline.loadTerms(mirror: Paths.dictionaryMirror, store: store)
    }
}

/// Owns the long-lived pieces and runs the dictation loop:
/// hotkey edge → gesture → capture → pipeline (persisted) → insert.
@MainActor
final class AppState: ObservableObject {
    struct Options {
        /// No hotkey, microphone, permissions, pill or menu: the control
        /// socket only (UTTER_HEADLESS_TEST).
        var headless = false
        /// Insert transcripts at the cursor. Off for the headless smoke.
        var insert = true
    }

    @Published private(set) var config: Config
    @Published private(set) var state: DictationState = .idle
    @Published private(set) var latched = false
    @Published private(set) var engineReady = false
    @Published private(set) var engineStatus = "loading"
    /// Every engine, from `EngineRegistry.list()`.
    @Published private(set) var engines: [EngineRegistry.Info] = []
    /// The latest download or load step, while one runs.
    @Published private(set) var engineProgress: EngineProgress?
    /// `ready`, `unavailable` or `disabled`.
    @Published private(set) var databaseState = "unavailable"
    @Published private(set) var recent: [Transcript] = []
    @Published private(set) var hotkeyHealth: HotkeyMonitor.Health = .needsPermission
    /// 0…1 while a model downloads.
    @Published private(set) var modelProgress: Double?
    private var downloading = false
    @Published private(set) var lastError: String?

    let options: Options
    let registry: EngineRegistry
    let pipeline: DictationPipeline
    /// One long-lived history service: connect, record (Postgres or spool,
    /// with its own reconnect), prune, and the dictionary store.
    private(set) var history: HistoryService
    /// Set while Postgres answers.
    var transcripts: TranscriptStore? { databaseState == "ready" ? history.transcripts : nil }
    var dictionaryStore: DictionaryStore? { databaseState == "ready" ? history.dictionary : nil }

    private let liveHistory: LiveHistory
    private let dictionary = DictionarySource()
    private var gesture: HotkeyGesture
    private var hotkey: HotkeyMonitor?
    private var capture: AudioCapture?
    private var inserter: TextInserter?
    let pill: RecordingPill?
    private var server: ControlServer?
    private var configWatcher: ConfigWatcher?
    private var mirrorWatcher: FileContentWatcher?
    private var target: DictationPipeline.Target?
    /// The live dictation in progress (`live.enabled`).
    private var live: LiveSession?
    private var inFlight = 0
    private var maintenance: Timer?
    private var lastPrune: Date?
    private var lastConnectAttempt: Date?

    init(options: Options) {
        let loaded: Config
        do {
            loaded = try ConfigStore.load()
        } catch {
            Log.error("\(error.localizedDescription); using defaults until config.json is fixed")
            loaded = Config()
        }
        self.options = options
        self.config = loaded
        AudioInputs.preference = loaded.audio.inputDevice
        self.registry = EngineRegistry(config: loaded)
        self.history = HistoryService(config: loaded)
        self.liveHistory = LiveHistory(history)
        self.gesture = HotkeyGesture(
            mode: HotkeyGesture.Mode(rawValue: loaded.hotkey.mode.rawValue) ?? .hybrid,
            holdThreshold: Double(loaded.hotkey.holdThresholdMs) / 1000
        )
        let registry = self.registry
        let dictionary = self.dictionary
        self.pipeline = DictationPipeline(
            config: loaded,
            engine: { id in try await registry.engine(id) },
            terms: { await dictionary.load() },
            recorder: liveHistory
        )
        self.pill = options.headless ? nil : RecordingPill()
        pill?.enabled = loaded.ui.showPill
    }

    // MARK: - Launch

    /// Starts everything. Throws when another instance owns the control socket.
    func launch() throws {
        try Paths.ensureAll()
        let server = ControlServer { [weak self] request in
            guard let self else { return .failure("Utter is shutting down") }
            return await self.handle(request)
        }
        do {
            try server.start()
            self.server = server
        } catch let error as ControlServer.StartError {
            if case .alreadyRunning = error { throw error }
            // Dictation works without the socket; only the CLI loses it.
            Log.error("control socket: \(error)")
        }

        if !options.headless {
            let monitor = HotkeyMonitor(binding: Self.binding(for: config))
            monitor.onInput = { [weak self] input, time in self?.feed(input, at: time) }
            monitor.onHealthChange = { [weak self] health in self?.hotkeyHealth = health }
            monitor.start()
            hotkeyHealth = monitor.health
            hotkey = monitor

            let capture = AudioCapture()
            let pill = self.pill
            capture.onLevel = { level in pill?.pushLevel(level) }
            capture.prewarm()
            self.capture = capture
            LoginItem.sync(enabled: config.ui.launchAtLogin)
        }
        if options.insert && !options.headless {
            inserter = TextInserter()
        }

        let configWatcher = ConfigWatcher { result in
            DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in self?.configChanged(result) } }
        }
        do {
            try configWatcher.start()
            self.configWatcher = configWatcher
        } catch {
            Log.warning("not watching config.json: \(error.localizedDescription)")
        }
        let mirrorWatcher = FileContentWatcher(file: Paths.dictionaryMirror) { [weak self] in
            guard let self else { return }
            Task {
                await self.pipeline.reloadDictionary()
                Log.info("dictionary reloaded (\(await self.pipeline.termCount) terms)")
            }
        }
        mirrorWatcher.start()
        self.mirrorWatcher = mirrorWatcher

        Task {
            // The mirror is local and fast; Postgres can take a while to start.
            await pipeline.reloadDictionary()
            await connectDatabase()
            if databaseState == "ready" { await pipeline.reloadDictionary() }
        }
        let registry = self.registry
        Task { [weak self] in
            await registry.setProgressHandler { progress in
                Task { @MainActor in self?.engineProgressed(progress) }
            }
            await registry.warm()
            await self?.refreshEngines()
        }
        maintenance = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.maintain() }
        }
    }

    func shutdown() {
        let history = self.history
        Task { await history.close() }
        configWatcher?.stop()
        mirrorWatcher?.stop()
        server?.stop()
        hotkey?.stop()
        capture?.cancel()
    }

    static func binding(for config: Config) -> HotkeyBinding {
        do {
            return try HotkeyBinding(parsing: config.hotkey.key)
        } catch {
            Log.warning("hotkey.key \"\(config.hotkey.key)\": \(error); using right_option")
            return .modifier(.rightOption)
        }
    }

    var binding: HotkeyBinding { Self.binding(for: config) }

    // MARK: - Engine and database

    /// Re-reads every engine's state; the active one drives the menu's status line.
    func refreshEngines() async {
        let list = await registry.list()
        engines = list
        guard let active = list.first(where: \.active) else { return }
        engineReady = active.ready
        // Phonon's own status says more ("compiling 2/3, using parakeet") than the progress phase.
        if let p = engineProgress, p.engine == active.id, p.phase == .downloading || p.phase == .compiling, active.id != "phonon" {
            engineStatus = p.fraction.map { "\(p.phase.rawValue) \(Int($0 * 100))%" } ?? p.phase.rawValue
        } else if active.status == "not downloaded" {
            engineStatus = "model not downloaded"
        } else if active.status == "not configured" {
            engineStatus = "set the server in Settings"
        } else {
            engineStatus = active.status
        }
    }

    private func engineProgressed(_ p: EngineProgress) {
        engineProgress = (p.phase == .ready || p.phase == .failed) ? nil : p
        if p.phase == .downloading { modelProgress = p.fraction ?? modelProgress ?? 0 }
        if p.phase == .failed { Log.error(p.detail) } else if p.phase == .ready { Log.info(p.detail) }
        Task { await refreshEngines() }
    }

    /// Downloads the active engine's model, then warms it.
    func downloadModel() {
        guard !downloading else { return }
        downloading = true
        modelProgress = 0
        let id = config.engine.active
        Task {
            do {
                try await registry.download(id)
                await registry.warm()
            } catch {
                lastError = "Download failed: \(Self.short(error))"
                Log.error("model download: \(error.localizedDescription)")
            }
            downloading = false
            modelProgress = nil
            await refreshEngines()
        }
    }

    /// Connects history (starting Homebrew Postgres once if it is down) and
    /// drains the spool. With history off, nothing is kept.
    func connectDatabase() async {
        lastConnectAttempt = Date()
        guard config.history.enabled else {
            databaseState = "disabled"
            dictionary.store = nil
            return
        }
        let state = await history.start()
        switch state {
        case .ready: databaseUp()
        case .unavailable(let why):
            databaseState = "unavailable"
            dictionary.store = nil
            Log.warning("history: Postgres unavailable (\(why)); transcripts go to the spool")
        }
    }

    private func databaseUp() {
        guard databaseState != "ready" else { return }
        databaseState = "ready"
        dictionary.store = history.dictionary
        Log.info("history: Postgres ready")
        Task {
            await pruneIfDue(force: true)
            await refreshRecent()
        }
    }

    /// A `history.*` change: a new service for the new database or switch.
    private func replaceHistory(_ config: Config) async {
        let old = history
        history = HistoryService(config: config)
        await liveHistory.set(history)
        databaseState = "unavailable"
        await connectDatabase()
        await old.close()
    }

    private func pruneIfDue(force: Bool = false) async {
        guard databaseState == "ready", config.history.enabled else { return }
        if !force, let lastPrune, Date().timeIntervalSince(lastPrune) < 3600 { return }
        lastPrune = Date()
        do {
            let r = try await history.prune(maxAgeDays: config.history.retentionDays, maxBytes: config.history.maxBytes)
            if r.deletedRows > 0 { Log.info("history: pruned \(r.deletedRows) rows") }
        } catch {
            Log.warning("history: prune failed: \(error.localizedDescription)")
        }
    }

    /// Every minute: notice Postgres coming back (HistoryService reconnects by
    /// itself after a failed insert; this covers an idle app), prune hourly.
    private func maintain() {
        // Builds the input once microphone access arrives (a no-op once built).
        if state == .idle { capture?.prewarm() }
        // Keeps the model resident: after hours idle macOS pages it out, and the next dictation
        // pays seconds to bring it back.
        if state == .idle {
            let registry = self.registry
            Task { await registry.keepWarm(ifIdleFor: 180) }
        }
        Task {
            if databaseState == "unavailable", config.history.enabled,
               Date().timeIntervalSince(lastConnectAttempt ?? .distantPast) > 300 {
                lastConnectAttempt = Date()
                if await history.reconnect() {
                    databaseUp()
                    await pipeline.reloadDictionary()
                }
            } else if databaseState == "ready" {
                await pruneIfDue()
            }
        }
    }

    func refreshRecent() async {
        guard let transcripts else { return }
        if let latest = try? await transcripts.latest(limit: 10) {
            recent = latest
        }
    }

    private func remember(_ t: Transcript) {
        recent.removeAll { $0.id == t.id }
        recent.insert(t, at: 0)
        if recent.count > 10 { recent.removeLast(recent.count - 10) }
    }

    // MARK: - Config

    /// Applies a change from the app (Settings, menu) and saves it.
    func updateConfig(_ change: (inout Config) -> Void) {
        var new = config
        change(&new)
        guard new != config else { return }
        do {
            try ConfigStore.save(new)
            apply(new)
        } catch {
            lastError = error.localizedDescription
            Log.error("saving config: \(error.localizedDescription)")
        }
    }

    private func configChanged(_ result: Result<Config, Error>) {
        switch result {
        case .success(let new):
            apply(new)
        case .failure(let error):
            lastError = error.localizedDescription
            Log.error("\(error.localizedDescription); keeping the previous settings")
            pill?.flash("config.json is invalid; keeping the previous settings")
        }
    }

    @discardableResult
    func reloadConfig() -> Bool {
        do {
            apply(try ConfigStore.load())
            return true
        } catch {
            lastError = error.localizedDescription
            Log.error("\(error.localizedDescription); keeping the previous settings")
            pill?.flash("config.json is invalid; keeping the previous settings")
            return false
        }
    }

    private func apply(_ new: Config) {
        let old = config
        guard new != old else { return }
        config = new
        lastError = nil

        if new.hotkey != old.hotkey {
            gesture.mode = HotkeyGesture.Mode(rawValue: new.hotkey.mode.rawValue) ?? .hybrid
            gesture.holdThreshold = Double(new.hotkey.holdThresholdMs) / 1000
            if new.hotkey.key != old.hotkey.key {
                if let action = gesture.reset() { perform(action) }
                hotkey?.setBinding(Self.binding(for: new))
                Log.info("hotkey is now \(Self.binding(for: new).displayName)")
            }
        }
        pill?.enabled = new.ui.showPill
        if new.audio.inputDevice != old.audio.inputDevice {
            AudioInputs.preference = new.audio.inputDevice
            Log.info("microphone is now \(AudioInputs.describe(new.audio.inputDevice))")
            // Rebuild the idle input unit for it now, not on the next press.
            if state == .idle { capture?.prewarm() }
        }
        if new.ui.launchAtLogin != old.ui.launchAtLogin, !options.headless {
            LoginItem.sync(enabled: new.ui.launchAtLogin)
        }
        Task {
            // The registry swaps engines only when no transcription runs, and warms a new active one.
            await registry.update(config: new)
            await pipeline.update(config: new)
            await refreshEngines()
            if new.history.enabled != old.history.enabled || new.history.databaseURL != old.history.databaseURL {
                await replaceHistory(new)
            }
        }
    }

    // MARK: - Dictation loop

    func feed(_ input: HotkeyGesture.Input, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let action = gesture.handle(input, at: time) else { return }
        perform(action)
    }

    private func perform(_ action: HotkeyGesture.Action) {
        switch action {
        case .start: beginRecording()
        case .latched:
            latched = true
            pill?.show(.recording(latched: true))
        case .stop: finishRecording()
        case .cancel: cancelRecording()
        }
    }

    private func beginRecording() {
        guard let capture else {
            _ = gesture.reset()
            return
        }
        // Only the cheap system-wide check here: key-down must start capture
        // at once. The focused-field check runs again before inserting.
        if IsSecureEventInputEnabled() {
            _ = gesture.reset()
            pill?.flash("Secure input is on, not recording")
            Log.info("secure input active; not recording")
            return
        }
        let front = FrontApp.current()
        target = DictationPipeline.Target(bundleId: front.bundleId, name: front.name)
        do {
            try capture.start()
        } catch {
            _ = gesture.reset()
            let message = (error as? CaptureError)?.userMessage ?? "Microphone failed to start"
            pill?.flash(message)
            Log.error("capture: \(error)")
            return
        }
        state = .recording
        latched = false
        hotkey?.setRecording(true)
        pill?.show(.recording(latched: false))
        if config.ui.sounds { NSSound(named: "Tink")?.play() }
        if config.live.enabled {
            startLive(capture.liveSource)
        } else {
            // A model paged out while idle comes back while the user talks, not after.
            let registry = self.registry
            Task { await registry.keepWarm(ifIdleFor: 60) }
        }
    }

    /// One live dictation: the transcriber (made as capture starts) and what types its words.
    private struct LiveSession {
        let transcriber: Task<LiveTranscriber?, Never>
        let typer: LiveTyper?
        let started: Date
    }

    private func startLive(_ source: any LiveAudioSource) {
        // LLM cleanup rewrites the whole text, so it cannot be typed as it comes.
        let typer = config.live.typing && !config.cleanup.enabled && inserter != nil ? LiveTyper() : nil
        let pill = config.live.preview ? self.pill : nil
        let pipeline = self.pipeline
        let transcriber = Task { () -> LiveTranscriber? in
            do {
                let live = try await pipeline.live(
                    source: source,
                    onCommit: { commit in
                        guard let typer else { return }
                        DispatchQueue.main.async { MainActor.assumeIsolated { typer.type(commit) } }
                    },
                    onPreview: pill.map { pill in
                        { text in DispatchQueue.main.async { MainActor.assumeIsolated { pill.showLive(text) } } }
                    }
                )
                await live.start()
                return live
            } catch {
                Log.error("live dictation: \(error.localizedDescription)")
                return nil
            }
        }
        live = LiveSession(transcriber: transcriber, typer: typer, started: Date())
    }

    /// Key-up in a live dictation: the last pass over the tail, the rest typed (or the whole text
    /// pasted when typing is off), then the transcript kept, off the typing path.
    private func finishLive(_ session: LiveSession, samples: [Float], keyUp: TimeInterval, target: DictationPipeline.Target?) {
        inFlight += 1
        Task {
            defer {
                inFlight -= 1
                if state == .transcribing, inFlight == 0 { state = .idle }
            }
            guard let live = await session.transcriber.value else {
                // The live session never started (engine error): one pass over the recording.
                _ = await transcribe(AudioBuffer16k(samples: samples), target: target, insert: inserter != nil)
                return
            }
            let result: LiveTranscriber.Result
            do {
                result = try await live.finish(audio: samples)
            } catch {
                if case DictationError.noSpeech = error {
                    Log.info(String(format: "dictation: no speech (%d ms audio, peak %.4f)", samples.count / 16, DictationPipeline.peak(samples)))
                    if state != .recording { pill?.hide() }
                } else {
                    Log.error("live dictation: \(error.localizedDescription)")
                    if state != .recording { pill?.flash("Transcription failed: \(Self.short(error))") }
                }
                return
            }
            // The final piece was handed to the main queue before `finish` returned: type it first.
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { c.resume() } }
            var finalText = result.finalText
            var inserted: TextInserter.Outcome?
            let how: String
            if let typer = session.typer, typer.isTyping {
                typer.close()
                how = "typed in \(typer.pieces) pieces"
            } else if session.typer?.off == .secureField {
                inserted = .secureField
                how = "secure field, not typed"
            } else if let inserter {
                finalText = await pipeline.cleanup(result.finalText)
                inserted = inserter.insert(
                    finalText, method: config.insert.method.rawValue,
                    restoreClipboard: config.insert.restoreClipboard, restoreDelayMs: config.insert.restoreDelayMs
                )
                how = "\(inserted!)"
            } else {
                how = "not inserted"
            }
            let done = session.typer?.isTyping == true ? (session.typer?.lastTyped ?? ProcessInfo.processInfo.systemUptime) : ProcessInfo.processInfo.systemUptime
            let latencyMs = max(0, Int(((done - keyUp) * 1000).rounded()))
            Log.info("live dictation: \(result.audioMs) ms audio, \(result.passes) passes, engine \(result.engineMs) ms, key-up to text \(latencyMs) ms (final pass \(result.finalPassMs) ms), \(finalText.count) chars, \(result.corrections.count) fixes, \(how)")
            if state != .recording {
                switch inserted {
                case .secureField?: pill?.flash("Secure field: saved to history, not inserted")
                case .copied?: pill?.flash("Copied: press ⌘V to paste")
                default: pill?.hide()
                }
            }
            let pipeline = self.pipeline
            let requested = live.engineID, started = session.started, registry = self.registry
            Task {
                let engine = await registry.lastServed(for: requested)
                let (transcript, persisted) = await pipeline.keep(result, finalText: finalText, engine: engine, startedAt: started,
                                                                  latencyMs: latencyMs, target: target)
                remember(transcript)
                if persisted == .failed { Log.warning("history: the last dictation was not saved") }
            }
        }
    }

    private func finishRecording() {
        guard let capture, state == .recording else { return }
        let keyUp = ProcessInfo.processInfo.systemUptime
        hotkey?.setRecording(false)
        latched = false
        let samples: [Float]
        do {
            samples = try capture.finish()
        } catch {
            if let session = live {
                live = nil
                Task { await session.transcriber.value?.cancel() }
            }
            state = inFlight > 0 ? .transcribing : .idle
            pill?.flash((error as? CaptureError)?.userMessage ?? "Recording failed")
            return
        }
        if config.ui.sounds { NSSound(named: "Pop")?.play() }
        let target = self.target
        self.target = nil
        state = .transcribing
        pill?.show(.transcribing)
        if let session = live {
            live = nil
            finishLive(session, samples: samples, keyUp: keyUp, target: target)
            return
        }
        Task { _ = await transcribe(AudioBuffer16k(samples: samples), target: target, insert: inserter != nil) }
    }

    private func cancelRecording() {
        guard state == .recording else { return }
        hotkey?.setRecording(false)
        latched = false
        capture?.cancel()
        target = nil
        var erased = 0
        if let session = live {
            live = nil
            // Deletes what was typed, if the same field still has focus.
            erased = session.typer?.cancel() ?? 0
            Task { await session.transcriber.value?.cancel() }
        }
        state = inFlight > 0 ? .transcribing : .idle
        pill?.hide()
        Log.info(erased > 0 ? "dictation cancelled, \(erased) typed characters deleted" : "dictation cancelled")
    }

    struct DictationResult {
        var outcome: DictationPipeline.Outcome
        var inserted: TextInserter.Outcome?
    }

    /// Runs the pipeline (which saves the transcript), then inserts it.
    private func transcribe(_ audio: AudioBuffer16k, target: DictationPipeline.Target?, insert: Bool) async -> Result<DictationResult, Error> {
        inFlight += 1
        defer {
            inFlight -= 1
            if state == .transcribing, inFlight == 0 { state = .idle }
        }
        do {
            let out = try await pipeline.process(audio, target: target)
            remember(out.transcript)
            var inserted: TextInserter.Outcome?
            if insert, let inserter {
                inserted = inserter.insert(
                    out.transcript.finalText,
                    method: config.insert.method.rawValue,
                    restoreClipboard: config.insert.restoreClipboard,
                    restoreDelayMs: config.insert.restoreDelayMs
                )
            }
            let t = out.transcript
            Log.info("dictation: \(t.audioMs) ms audio, engine \(out.engineMs) ms, total \(t.latencyMs) ms, \(t.finalText.count) chars, \(t.corrections.count) fixes, \(out.persisted.rawValue), \(inserted.map { "\($0)" } ?? "not inserted")")
            if state != .recording {
                switch (inserted, out.persisted) {
                case (.secureField?, _): pill?.flash("Secure field: saved to history, not inserted")
                case (.copied?, _): pill?.flash("Copied: press ⌘V to paste")
                case (_, .failed): pill?.flash("Inserted, but not saved to history")
                default: pill?.hide()
                }
            }
            return .success(DictationResult(outcome: out, inserted: inserted))
        } catch {
            if case DictationError.noSpeech = error {
                // Says why nothing was typed: too short, or the microphone heard silence.
                Log.info(String(format: "dictation: no speech (%d ms audio, peak %.4f)", audio.durationMs, DictationPipeline.peak(audio.samples)))
            }
            if state != .recording {
                if case DictationError.noSpeech = error { pill?.hide() } else { pill?.flash("Transcription failed: \(Self.short(error))") }
            }
            if !(error is DictationError) { Log.error("transcription: \(error.localizedDescription)") }
            return .failure(error)
        }
    }

    // MARK: - Control socket

    func handle(_ request: ControlRequest) async -> ControlResponse {
        switch request {
        case .status:
            return .success(status: await status())
        case .start, .stop, .toggle, .cancel:
            guard capture != nil else { return .failure("no microphone in headless mode; use dictate_file") }
            let input: HotkeyGesture.Input
            switch request {
            case .start: input = .commandStart
            case .stop: input = .commandStop
            case .toggle: input = .commandToggle
            default: input = .commandCancel
            }
            feed(input)
            return .success(status: await status())
        case .reload:
            let ok = reloadConfig()
            // A model installed from the CLI since launch: load it now (a no-op when ready).
            await registry.warm()
            await pipeline.reloadDictionary()
            let n = await pipeline.termCount
            return ok ? .success(message: "reloaded config and \(n) dictionary terms") : .failure(lastError ?? "invalid config")
        case .insertTest(let text):
            guard let inserter else { return .failure("insertion is disabled in this instance") }
            let outcome = inserter.insert(
                text, method: config.insert.method.rawValue,
                restoreClipboard: config.insert.restoreClipboard, restoreDelayMs: config.insert.restoreDelayMs
            )
            return outcome == .secureField ? .failure("a secure field has focus; nothing inserted") : .success(message: "\(outcome)")
        case .dictateFile(let path):
            let audio: AudioBuffer16k
            do {
                audio = try AudioBuffer16k(contentsOf: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
            } catch {
                return .failure(error.localizedDescription)
            }
            let front = options.headless ? FrontApp(bundleId: nil, name: nil) : FrontApp.current()
            let target = DictationPipeline.Target(bundleId: front.bundleId, name: front.name)
            if state == .idle { state = .transcribing }
            pill?.show(.transcribing)
            switch await transcribe(audio, target: target, insert: inserter != nil) {
            case .success(let r):
                let where_ = r.inserted.map { "inserted: \($0)" } ?? "not inserted (insertion disabled)"
                return .success(transcript: r.outcome.transcript, message: "\(where_); history: \(r.outcome.persisted.rawValue)")
            case .failure(let error):
                return .failure(error.localizedDescription)
            }
        }
    }

    func status() async -> AppStatus {
        let perms = PermissionState.current
        return AppStatus(
            state: state,
            engine: config.engine.active,
            model: DictationPipeline.modelName(config.engine.active, config),
            engineReady: engineReady,
            engineStatus: engineStatus,
            hotkey: config.hotkey.key,
            mode: config.hotkey.mode,
            database: databaseState,
            spooled: await history.spool.count(),
            permissions: PermissionStatus(
                microphone: perms.microphone.rawValue,
                accessibility: perms.accessibility.rawValue,
                inputMonitoring: perms.inputMonitoring.rawValue
            ),
            microphone: AudioInputs.describe(config.audio.inputDevice)
        )
    }

    // MARK: - Actions from the UI

    func copy(_ text: String) {
        if let inserter {
            inserter.copy(text)
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    /// Adds `canonical` (and its heard-as spellings) to the dictionary.
    func addWord(_ canonical: String, heardAs: [String]) async throws {
        let word = canonical.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty else { return }
        guard let store = dictionaryStore else {
            throw UtterError.databaseUnavailable("Postgres is not running, so the word could not be saved")
        }
        if heardAs.isEmpty {
            let existing = try await store.list()
            if !existing.contains(where: { $0.canonical == word }) {
                try await store.upsert(DictionaryTerm(canonical: word, kind: word.hasPrefix("/") ? .command : .word, source: "user"))
            }
        } else {
            for alias in heardAs {
                try await store.fix(wrong: alias, right: word)
            }
        }
        await pipeline.reloadDictionary()
    }

    /// Suspends the hotkey while Settings records a new one.
    func setHotkeySuspended(_ on: Bool) {
        if on, let action = gesture.reset() { perform(action) }
        hotkey?.setSuspended(on)
    }

    static func short(_ error: Error) -> String {
        let text = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        return text.count > 90 ? String(text.prefix(87)) + "…" : text
    }
}
