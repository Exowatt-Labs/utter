// Adapted from Parrot (https://github.com/humanitas-labs/parrot), Permissions.swift.
// Copyright (c) 2026 Humanitas Labs. MIT License; see THIRD_PARTY_NOTICES.md.

import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics

/// The three grants Utter needs, read at one moment. Reading never prompts.
struct PermissionState: Equatable {
    enum Grant: String, Equatable {
        case granted
        case denied
        case notDetermined = "not_determined"
    }

    var microphone: Grant
    var accessibility: Grant
    var inputMonitoring: Grant

    var allGranted: Bool { microphone == .granted && accessibility == .granted && inputMonitoring == .granted }

    static var current: PermissionState {
        let mic: Grant
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: mic = .granted
        case .notDetermined: mic = .notDetermined
        default: mic = .denied
        }
        // Accessibility and Input Monitoring have no "not asked yet" state
        // that can be read without asking.
        return PermissionState(
            microphone: mic,
            accessibility: AXIsProcessTrusted() ? .granted : .denied,
            inputMonitoring: CGPreflightListenEventAccess() ? .granted : .denied
        )
    }
}

enum Permissions {
    enum Kind: CaseIterable {
        case microphone, accessibility, inputMonitoring

        var title: String {
            switch self {
            case .microphone: return "Microphone"
            case .accessibility: return "Accessibility"
            case .inputMonitoring: return "Input Monitoring"
            }
        }

        var why: String {
            switch self {
            case .microphone: return "Hear you while the hotkey is down."
            case .accessibility: return "Paste the text where your cursor is."
            case .inputMonitoring: return "Notice the hotkey in every app."
            }
        }

        var pane: String {
            switch self {
            case .microphone: return "Privacy_Microphone"
            case .accessibility: return "Privacy_Accessibility"
            case .inputMonitoring: return "Privacy_ListenEvent"
            }
        }
    }

    static func grant(_ kind: Kind, in state: PermissionState) -> PermissionState.Grant {
        switch kind {
        case .microphone: return state.microphone
        case .accessibility: return state.accessibility
        case .inputMonitoring: return state.inputMonitoring
        }
    }

    /// Asks macOS. Only from a button the user pressed: each of these can
    /// show a system prompt the first time.
    static func request(_ kind: Kind, then done: @escaping @MainActor () -> Void) {
        switch kind {
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in
                    DispatchQueue.main.async { MainActor.assumeIsolated { done() } }
                }
                return
            }
            openSettings(kind)
        case .accessibility:
            // The documented value of kAXTrustedCheckOptionPrompt, which Swift 6 flags as a global var.
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            if !AXIsProcessTrustedWithOptions(options) { openSettings(kind) }
        case .inputMonitoring:
            if !CGRequestListenEventAccess() { openSettings(kind) }
        }
        Task { @MainActor in done() }
    }

    static func openSettings(_ kind: Kind) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(kind.pane)") else { return }
        NSWorkspace.shared.open(url)
    }
}
