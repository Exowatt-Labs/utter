import AppKit
import UtterCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var state: AppState?
    private var menuBar: MenuBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let state = AppState(options: .init())
        do {
            try state.launch()
        } catch {
            // Another Utter owns the socket and the hotkey; one is enough.
            Log.info("\(error); quitting")
            NSApp.terminate(nil)
            return
        }
        self.state = state
        menuBar = MenuBarController(state: state)
        Onboarding.showIfNeeded(state: state)
    }

    func applicationWillTerminate(_ notification: Notification) {
        state?.shutdown()
        // Utter's own Postgres runs while the app does (an upgrade or uninstall quits the app).
        if let config = state?.config, config.history.enabled,
           (try? DatabaseLocation(url: config.history.databaseURL))?.isManaged == true {
            ManagedPostgres.stop()
        }
    }
}

/// UTTER_HEADLESS_TEST: the dictation pipeline behind the control socket,
/// nothing else.
enum Headless {
    @MainActor static func run(wav: String?) -> Never {
        Log.echo = true
        let state = AppState(options: .init(headless: true, insert: false))
        do {
            try state.launch()
        } catch {
            Log.error("headless: \(error)")
            exit(2)
        }
        Log.info("headless: serving \(Paths.controlSocket.path)")

        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated { state.shutdown() }
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }

        if let wav {
            // ControlClient blocks, so it runs off the main thread, which
            // must stay free to serve the request.
            DispatchQueue.global().async {
                let started = Date()
                do {
                    let response = try ControlClient().send(.dictateFile(path: wav), timeout: 600)
                    let line = (try? ControlCodec.encodeLine(response)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    FileHandle.standardOutput.write(Data(line.utf8))
                    if let t = response.transcript {
                        print("transcript: \(t.finalText)")
                        print("raw: \(t.rawText)")
                        print(String(format: "engine: %@ · audio %d ms · latency %d ms · round trip %.0f ms",
                                     t.engine, t.audioMs, t.latencyMs, Date().timeIntervalSince(started) * 1000))
                    }
                    if let message = response.message { print("message: \(message)") }
                    if let error = response.error { print("error: \(error)") }
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { state.shutdown() }
                        exit(response.ok ? 0 : 1)
                    }
                } catch {
                    print("error: \(error.localizedDescription)")
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { state.shutdown() }
                        exit(1)
                    }
                }
            }
        }
        // Not dispatchMain(): that retires the main thread, so main-queue
        // blocks would run elsewhere and timers would never fire.
        while true { RunLoop.main.run() }
    }

    @MainActor private static var signalSources: [DispatchSourceSignal] = []
}
