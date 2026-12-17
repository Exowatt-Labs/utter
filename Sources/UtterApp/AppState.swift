import AppKit
import UtterCore

/// Owns the app's long-lived objects. Scaffold stub, owned by the app worker.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var menuBar: MenuBarController?
    private(set) var config = Config()

    func applicationDidFinishLaunching(_ notification: Notification) {
        config = (try? ConfigStore.load()) ?? Config()
        menuBar = MenuBarController()
    }
}
