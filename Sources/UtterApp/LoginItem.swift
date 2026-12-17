// Adapted from Parrot (https://github.com/humanitas-labs/parrot), LoginItem.swift.
// Copyright (c) 2026 Humanitas Labs. MIT License; see THIRD_PARTY_NOTICES.md.

import Foundation
import ServiceManagement

/// Launch at login through `SMAppService.mainApp`: macOS starts Utter.app
/// itself and lists it under System Settings → General → Login Items. Only
/// works from the app bundle; a bare `swift build` binary has none.
enum LoginItem {
    static var isAvailable: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    static var isEnabled: Bool {
        switch SMAppService.mainApp.status {
        case .enabled, .requiresApproval: return true
        default: return false
        }
    }

    /// Brings the registration in line with `ui.launchAtLogin`. Quiet when
    /// it already matches, so launching does not re-register every time.
    static func sync(enabled: Bool) {
        guard isAvailable, enabled != isEnabled else { return }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            Log.info("launch at login \(enabled ? "on" : "off")")
        } catch {
            Log.warning("launch at login: \(error.localizedDescription)")
        }
    }
}
