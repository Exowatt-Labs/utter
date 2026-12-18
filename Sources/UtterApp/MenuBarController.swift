import AppKit
import Combine
import UtterCore

/// The status item (SF Symbol `waveform`, red while recording) and its menu,
/// rebuilt each time it opens so it always shows the current state.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let state: AppState
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var observers: Set<AnyCancellable> = []

    init(state: AppState) {
        self.state = state
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        item.button?.toolTip = "Utter"
        updateIcon()
        state.$state.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.updateIcon() } }
        }.store(in: &observers)
    }

    private func updateIcon() {
        guard let button = item.button else { return }
        let recording = state.state == .recording
        let symbol = state.state == .transcribing ? "waveform.badge.ellipsis" : "waveform"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Utter")
            ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: "Utter")
        image?.isTemplate = true
        button.image = image
        button.contentTintColor = recording ? .systemRed : nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let config = state.config

        menu.addItem(disabled(statusLine()))
        menu.addItem(disabled(hotkeyLine()))
        if let error = state.lastError {
            menu.addItem(disabled("⚠︎ \(error)"))
        }
        menu.addItem(.separator())

        let recent = NSMenuItem(title: "Recent", action: nil, keyEquivalent: "")
        let recentMenu = NSMenu()
        if state.recent.isEmpty {
            recentMenu.addItem(disabled("Nothing dictated yet"))
        }
        for t in state.recent.prefix(10) {
            let entry = action(Self.preview(t.finalText), #selector(copyRecent(_:)))
            entry.representedObject = t.finalText
            entry.toolTip = "Click to copy"
            recentMenu.addItem(entry)
        }
        recent.submenu = recentMenu
        menu.addItem(recent)
        menu.addItem(action("Voice Clipboard…", #selector(openHistory), key: "y"))
        menu.addItem(action("Add Word…", #selector(addWord)))

        let engine = NSMenuItem(title: "Engine", action: nil, keyEquivalent: "")
        let engineMenu = NSMenu()
        for (id, title) in [("phonon", "Phonon (on this Mac, fastest)"), ("parakeet", "Parakeet (on this Mac)"),
                            ("whisper", "Whisper (on this Mac, most accurate)"), ("openai", "OpenAI-compatible server")] {
            let status = state.engines.first(where: { $0.id == id })?.status ?? ""
            let e = action(status.isEmpty ? title : "\(title) · \(status)", #selector(chooseEngine(_:)))
            e.representedObject = id
            e.state = config.engine.active == id ? .on : .off
            engineMenu.addItem(e)
        }
        engine.submenu = engineMenu
        menu.addItem(engine)
        menu.addItem(microphoneItem(config.audio.inputDevice))
        menu.addItem(.separator())

        menu.addItem(action("Settings…", #selector(openSettings), key: ","))
        menu.addItem(action("Check Permissions…", #selector(openOnboarding)))
        let login = action("Launch at Login", #selector(toggleLogin))
        login.state = config.ui.launchAtLogin ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(action("Quit Utter", #selector(quit), key: "q"))

        Task {
            await state.refreshRecent()
            await state.refreshEngines()
        }
    }

    /// Microphone ▸ System Default (name) / each input device / a chosen one that is unplugged.
    private func microphoneItem(_ preference: String) -> NSMenuItem {
        let devices = AudioInputs.list()
        let chosen = AudioInputs.match(preference, in: devices)
        let followDefault = AudioInputs.isDefault(preference)
        let item = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.autoenablesItems = false
        let systemName = devices.first(where: \.isDefault)?.name
        let system = action(systemName.map { "System Default (\($0))" } ?? "System Default", #selector(chooseMicrophone(_:)))
        system.representedObject = ""
        system.state = followDefault ? .on : .off
        sub.addItem(system)
        sub.addItem(.separator())
        if devices.isEmpty { sub.addItem(disabled("No microphones found")) }
        for d in devices {
            let e = action(d.name, #selector(chooseMicrophone(_:)))
            e.representedObject = d.name
            e.state = !followDefault && chosen?.id == d.id ? .on : .off
            sub.addItem(e)
        }
        if !followDefault, chosen == nil {
            let missing = disabled("\(preference) (not connected, using the default)")
            missing.state = .on
            sub.addItem(missing)
        }
        item.submenu = sub
        return item
    }

    private func statusLine() -> String {
        let names = ["phonon": "Phonon", "whisper": "Whisper", "parakeet": "Parakeet", "openai": "OpenAI-compatible"]
        let engine = names[state.config.engine.active] ?? state.config.engine.active
        switch state.state {
        case .recording: return "\(engine) · recording"
        case .transcribing: return "\(engine) · transcribing…"
        case .idle:
            if let p = state.modelProgress { return "\(engine) · downloading \(Int(p * 100))%" }
            return "\(engine) · \(state.engineStatus)"
        }
    }

    private func hotkeyLine() -> String {
        // Chords are Carbon hotkeys and need no permission; modifier keys need the event tap.
        if case .modifier = state.binding {
            if state.hotkeyHealth == .needsPermission { return "Hotkey needs Input Monitoring" }
            if state.hotkeyHealth == .tapDisabled { return "Hotkey paused by macOS" }
        }
        let mode: String
        switch state.config.hotkey.mode {
        case .hold: mode = "hold to talk"
        case .toggle: mode = "tap to start and stop"
        case .hybrid: mode = "hold or tap"
        }
        return "\(state.binding.displayName): \(mode)"
    }

    static func preview(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 60 ? String(flat.prefix(57)) + "…" : flat
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func action(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func copyRecent(_ sender: NSMenuItem) {
        if let text = sender.representedObject as? String { state.copy(text) }
    }

    @objc private func openHistory() { HistoryWindow.show(state: state) }
    @objc private func openSettings() { SettingsWindow.show(state: state) }
    @objc private func openOnboarding() { Onboarding.show(state: state) }
    @objc private func addWord() { AddWordDialog.run(state: state) }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func chooseEngine(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        if id == "openai", state.config.engine.openai.baseURL.isEmpty {
            // Nothing leaves the Mac until a server is set on purpose.
            SettingsWindow.show(state: state)
            return
        }
        state.updateConfig { $0.engine.active = id }
    }

    @objc private func chooseMicrophone(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        state.updateConfig { $0.audio.inputDevice = name }
    }

    @objc private func toggleLogin() {
        state.updateConfig { $0.ui.launchAtLogin.toggle() }
    }
}

/// Menu → Add Word: a word (or `/command`) and, optionally, how it gets misheard.
@MainActor
enum AddWordDialog {
    static func run(state: AppState) {
        let alert = NSAlert()
        alert.messageText = "Add Word"
        alert.informativeText = "Utter will spell it this way. Add what it gets heard as, comma-separated, if you know."
        let word = NSTextField(string: "")
        word.placeholderString = "Word or /command"
        let heard = NSTextField(string: "")
        heard.placeholderString = "Heard as (optional), e.g. cooper netties"
        let stack = NSStackView(views: [word, heard])
        stack.orientation = .vertical
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 300, height: 54)
        word.frame.size.width = 300
        heard.frame.size.width = 300
        alert.accessoryView = stack
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = word
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let canonical = word.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let aliases = heard.stringValue.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !canonical.isEmpty else { return }
        Task {
            do {
                try await state.addWord(canonical, heardAs: aliases)
                state.pill?.flash("Added \(canonical)")
            } catch {
                let fail = NSAlert()
                fail.messageText = "Couldn't add \(canonical)"
                fail.informativeText = error.localizedDescription
                fail.runModal()
            }
        }
    }
}
