import AppKit
import UtterCore

/// The status item and its menu. Scaffold stub, owned by the app worker.
@MainActor
final class MenuBarController: NSObject {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

    override init() {
        super.init()
        item.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Utter")
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Utter \(UtterVersion.current)", action: nil, keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Utter", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
    }
}
