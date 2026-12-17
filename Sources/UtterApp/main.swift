import AppKit
import UtterCore

// UTTER_HEADLESS_TEST=1 runs without UI, hotkey, microphone or permission
// checks that could prompt: the control socket only, insertion off. With
// UTTER_HEADLESS_WAV=<file> it also sends itself `dictate_file`, prints the
// response and exits (0 on success). Pair with UTTER_HOME for isolation.
let environment = ProcessInfo.processInfo.environment

if environment["UTTER_HEADLESS_TEST"] == "1" {
    MainActor.assumeIsolated { Headless.run(wav: environment["UTTER_HEADLESS_WAV"]) }
} else {
    // Menu-bar only: no Dock icon, no main window.
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
