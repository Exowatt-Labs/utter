import AppKit
import SwiftUI
import UtterCore

/// Settings: every change is written to config.json at once (text fields
/// after a short pause), so the CLI, the file and this window always agree.
@MainActor
enum SettingsWindow {
    private static var window: NSWindow?

    static func show(state: AppState) {
        let window = self.window ?? makeWindow(state: state)
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private static func makeWindow(state: AppState) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "Utter Settings"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SettingsView(state: state))
        window.setContentSize(NSSize(width: 520, height: 640))
        window.center()
        return window
    }
}

/// The form's copy of the config. (`@State` is a macro in this SDK that the
/// Command Line Tools cannot expand, so view state lives in ObservableObjects.)
@MainActor
final class SettingsModel: ObservableObject {
    @Published var draft: Config
    var saveTask: Task<Void, Never>?

    init(config: Config) {
        draft = config
    }
}

struct SettingsView: View {
    @ObservedObject var state: AppState
    @StateObject private var model: SettingsModel

    init(state: AppState) {
        self.state = state
        _model = StateObject(wrappedValue: SettingsModel(config: state.config))
    }

    var body: some View {
        Form {
            Section("Hotkey") {
                LabeledContent("Shortcut") {
                    HotkeyRecorder(state: state, value: $model.draft.hotkey.key)
                }
                Picker("Mode", selection: $model.draft.hotkey.mode) {
                    Text("Hold to talk, or tap to start and stop").tag(Config.Hotkey.Mode.hybrid)
                    Text("Hold to talk").tag(Config.Hotkey.Mode.hold)
                    Text("Tap to start and stop").tag(Config.Hotkey.Mode.toggle)
                }
                if model.draft.hotkey.mode != .toggle {
                    Stepper(value: $model.draft.hotkey.holdThresholdMs, in: 100...1500, step: 50) {
                        LabeledContent("Hold threshold", value: "\(model.draft.hotkey.holdThresholdMs) ms")
                    }
                }
                Text("Esc cancels a dictation.").font(.callout).foregroundStyle(.secondary)
            }

            Section("Engine") {
                Picker("Engine", selection: $model.draft.engine.active) {
                    Text("Whisper (on this Mac)").tag("whisper")
                    Text("Parakeet (on this Mac)").tag("parakeet")
                    Text("OpenAI-compatible server").tag("openai")
                }
                switch model.draft.engine.active {
                case "whisper":
                    LabeledContent("Model", value: model.draft.engine.whisper.model)
                    ModelRow(state: state)
                case "parakeet":
                    ModelRow(state: state)
                default:
                    TextField("Server URL", text: $model.draft.engine.openai.baseURL, prompt: Text("https://host/v1"))
                    TextField("Model", text: $model.draft.engine.openai.model)
                    KeyFileField(path: $model.draft.engine.openai.apiKeyFile)
                    Toggle("Send dictionary words as a prompt", isOn: $model.draft.engine.openai.sendPrompt)
                    Stepper(value: $model.draft.engine.openai.timeoutSeconds, in: 5...120, step: 5) {
                        LabeledContent("Timeout", value: "\(model.draft.engine.openai.timeoutSeconds) s")
                    }
                    Text("Audio is sent to this server when it is the active engine.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                LabeledContent("Status", value: state.engineStatus)
            }

            Section("Dictionary") {
                Toggle("Correct with my dictionary", isOn: $model.draft.dictionary.enabled)
                Toggle("Match words that sound alike", isOn: $model.draft.dictionary.phonetic)
                    .disabled(!model.draft.dictionary.enabled)
                Toggle("Hint Whisper with dictionary words", isOn: $model.draft.engine.whisper.usePrompt)
                    .disabled(!model.draft.dictionary.enabled)
                Text("Add words from the menu, or with `utter dict add` and `utter dict fix`.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            Section("Cleanup with a language model") {
                Toggle("Rewrite each transcript", isOn: $model.draft.cleanup.enabled)
                if model.draft.cleanup.enabled {
                    TextField("Server URL", text: $model.draft.cleanup.baseURL, prompt: Text("https://host/v1"))
                    TextField("Model", text: $model.draft.cleanup.model)
                    KeyFileField(path: $model.draft.cleanup.apiKeyFile)
                    TextField("Instructions", text: $model.draft.cleanup.prompt, prompt: Text("Default"), axis: .vertical)
                        .lineLimit(2...5)
                    Text("Transcript text is sent to this server.").font(.callout).foregroundStyle(.secondary)
                }
            }

            Section("History") {
                Toggle("Keep every transcript", isOn: $model.draft.history.enabled)
                Stepper(value: $model.draft.history.retentionDays, in: 1...365) {
                    LabeledContent("Keep for", value: "\(model.draft.history.retentionDays) days")
                }
                .disabled(!model.draft.history.enabled)
                Picker("Size limit", selection: $model.draft.history.maxBytes) {
                    ForEach(Self.sizes, id: \.self) { bytes in
                        Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)).tag(bytes)
                    }
                }
                .disabled(!model.draft.history.enabled)
                LabeledContent("Database", value: state.databaseState)
            }

            Section("Insert") {
                Picker("Method", selection: $model.draft.insert.method) {
                    Text("Paste").tag(Config.Insert.Method.paste)
                    Text("Accessibility").tag(Config.Insert.Method.accessibility)
                }
                Toggle("Restore the clipboard after pasting", isOn: $model.draft.insert.restoreClipboard)
            }

            Section("General") {
                Toggle("Show the recording pill", isOn: $model.draft.ui.showPill)
                Toggle("Play sounds", isOn: $model.draft.ui.sounds)
                Toggle("Launch at login", isOn: $model.draft.ui.launchAtLogin)
            }

            if let error = state.lastError {
                Text(error).foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 460, minHeight: 420)
        .onChange(of: model.draft) { _, new in save(new) }
        .onReceive(state.$config) { current in
            // A change from the CLI or the file shows up here.
            if current != model.draft, model.saveTask == nil { model.draft = current }
        }
    }

    private static var sizes: [Int64] {
        let gb: Int64 = 1 << 30
        return [1, 2, 5, 10, 20, 50].map { $0 * gb }
    }

    /// Toggles and pickers save at once; typing saves after a pause.
    private func save(_ new: Config) {
        model.saveTask?.cancel()
        model.saveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            model.saveTask = nil
            state.updateConfig { $0 = new }
        }
    }
}

/// The active engine's model: downloading or loading, ready, or a Download button.
struct ModelRow: View {
    @ObservedObject var state: AppState

    var body: some View {
        let info = state.engines.first(where: \.active)
        if let progress = state.modelProgress {
            ProgressView(value: progress) { Text("Downloading") }
        } else if let p = state.engineProgress, p.engine == info?.id {
            LabeledContent("Model") {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(p.detail).foregroundStyle(.secondary)
                }
            }
        } else if info?.installed == true || info?.remote == true {
            LabeledContent("Model", value: info?.status ?? "")
        } else {
            LabeledContent("Model") {
                Button("Download") { state.downloadModel() }
            }
        }
    }
}

/// A path to a 0600 file holding an API key, with a file picker. The key
/// itself never goes into config.json.
struct KeyFileField: View {
    @Binding var path: String

    var body: some View {
        HStack {
            TextField("API key file", text: $path, prompt: Text("~/.config/utter/key"))
            Button("Choose…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = false
                panel.showsHiddenFiles = true
                if panel.runModal() == .OK, let url = panel.url { path = url.path }
            }
        }
    }
}

/// Click, then press a modifier key on its own (Right ⌥) or a shortcut
/// (⌃⌥Space). Esc cancels. The live hotkey is paused while it listens.
struct HotkeyRecorder: View {
    @ObservedObject var state: AppState
    @Binding var value: String
    @StateObject private var model = HotkeyRecorderModel()

    var body: some View {
        HStack(spacing: 8) {
            if let message = model.message {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }
            Button(model.listening ? "Press a key…" : displayName) {
                if model.listening {
                    model.stop()
                } else {
                    model.start(
                        onDone: { binding in
                            if let binding { value = binding.configString }
                            state.setHotkeySuspended(false)
                        }
                    )
                    state.setHotkeySuspended(true)
                }
            }
            .frame(minWidth: 120)
        }
        .onDisappear {
            if model.listening { model.stop() }
        }
    }

    private var displayName: String {
        (try? HotkeyBinding(parsing: value).displayName) ?? value
    }
}

@MainActor
final class HotkeyRecorderModel: ObservableObject {
    @Published private(set) var listening = false
    @Published private(set) var message: String?
    private var monitor: Any?
    private var onDone: ((HotkeyBinding?) -> Void)?
    /// A modifier went down with nothing else held; released alone, it is the hotkey.
    private var candidate: ModifierKey?

    func start(onDone: @escaping (HotkeyBinding?) -> Void) {
        self.onDone = onDone
        listening = true
        message = nil
        candidate = nil
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) ?? event }
        }
    }

    func stop(with binding: HotkeyBinding? = nil) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        listening = false
        let done = onDone
        onDone = nil
        done?(binding)
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        let flags = UInt64(event.modifierFlags.rawValue)
        if event.type == .keyDown {
            let modifiers = ChordModifiers(eventFlags: flags)
            if event.keyCode == 53, modifiers.isEmpty {
                stop()
                return nil
            }
            do {
                stop(with: try HotkeyBinding(recordedKeyCode: UInt32(event.keyCode), modifiers: modifiers))
            } catch HotkeyBinding.ParseError.unsupportedKey {
                message = "That key can't be the hotkey"
            } catch {
                message = modifiers.isEmpty ? "Add ⌃, ⌥, ⌘ or ⇧, or press a modifier alone" : "That shortcut can't be the hotkey"
            }
            return nil
        }
        // flagsChanged
        let code = Int64(event.keyCode)
        guard let key = ModifierKey(keyCode: code) else { return event }
        let down = flags & key.flagMask != 0
        let others = flags & ModifierKey.chordFlagMask & ~key.flagMask
        if down {
            candidate = (others == 0 && candidate == nil) ? key : nil
        } else if candidate == key {
            stop(with: .modifier(key))
        } else {
            candidate = nil
        }
        return event
    }
}
