// Layout and permission flow adapted from Parrot (https://github.com/humanitas-labs/parrot),
// OnboardingWindow.swift. Copyright (c) 2026 Humanitas Labs. MIT License; see THIRD_PARTY_NOTICES.md.

import AppKit
import Combine
import SwiftUI
import UtterCore

/// First launch, and later whenever a grant or the model is missing: the
/// three permissions with live status and a button each, and the model
/// download. Nothing asks macOS for a permission until its button is pressed.
@MainActor
enum Onboarding {
    private static var window: NSWindow?
    private static let delegate = Delegate()

    static var marker: URL { Paths.appSupport.appendingPathComponent(".onboarded") }

    static func showIfNeeded(state: AppState) {
        let firstRun = !FileManager.default.fileExists(atPath: marker.path)
        let modelMissing = state.config.engine.active == "whisper"
            && !ModelManager().isInstalled(whisperModel: state.config.engine.whisper.model)
        if firstRun || !PermissionState.current.allGranted || modelMissing {
            // After the run loop is up, so activation brings it forward.
            DispatchQueue.main.async { MainActor.assumeIsolated { show(state: state) } }
        }
    }

    static func show(state: AppState) {
        let window = self.window ?? makeWindow(state: state)
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    fileprivate static func finish() {
        try? Paths.ensureDirectory(Paths.appSupport)
        FileManager.default.createFile(atPath: marker.path, contents: Data())
        window?.close()
    }

    private static func makeWindow(state: AppState) -> NSWindow {
        let host = NSHostingView(rootView: OnboardingView(state: state))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: host.fittingSize),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.contentView = host
        window.title = "Welcome to Utter"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = delegate
        window.center()
        return window
    }

    private final class Delegate: NSObject, NSWindowDelegate {
        func windowWillClose(_ notification: Notification) {
            MainActor.assumeIsolated {
                // Closing counts as done; the menu's Check Permissions reopens it.
                FileManager.default.createFile(atPath: Onboarding.marker.path, contents: Data())
                Onboarding.window = nil
            }
        }
    }
}

@MainActor
final class PermissionsModel: ObservableObject {
    @Published var current = PermissionState.current

    func refresh() {
        let now = PermissionState.current
        if now != current { current = now }
    }
}

struct OnboardingView: View {
    @ObservedObject var state: AppState
    @StateObject private var permissions = PermissionsModel()
    /// macOS has no change notification for these grants; re-read each second.
    private let recheck = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "waveform")
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(.primary)
            Text("Utter")
                .font(.system(size: 24, weight: .semibold))
                .padding(.top, 12)
            Text("Press \(state.binding.displayName), speak, and the text lands at your cursor.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 4)

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 14) {
                ForEach(Permissions.Kind.allCases, id: \.self) { kind in
                    GridRow {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(kind.title)
                            Text(kind.why).font(.caption).foregroundStyle(.secondary)
                        }
                        permissionControl(kind)
                    }
                }
                Divider().gridCellColumns(2)
                GridRow {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Speech model")
                        Text(modelSubtitle).font(.caption).foregroundStyle(.secondary)
                    }
                    modelControl
                }
            }
            .padding(.top, 28)

            Button("Done") { Onboarding.finish() }
                .keyboardShortcut(.defaultAction)
                .controlSize(.large)
                .padding(.top, 28)

            Label("Speech is transcribed on this Mac unless you choose a server engine.", systemImage: "lock.fill")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.top, 12)
        }
        .padding(.horizontal, 36)
        .padding(.top, 40)
        .padding(.bottom, 24)
        .frame(width: 480)
        .onReceive(recheck) { _ in permissions.refresh() }
    }

    @ViewBuilder
    private func permissionControl(_ kind: Permissions.Kind) -> some View {
        let grant = Permissions.grant(kind, in: permissions.current)
        HStack {
            Spacer(minLength: 0)
            if grant == .granted {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.secondary)
            } else if kind == .microphone, grant == .notDetermined {
                Button("Allow") { Permissions.request(kind) { permissions.refresh() } }
            } else {
                Button("Open System Settings") { Permissions.request(kind) { permissions.refresh() } }
            }
        }
        .frame(minWidth: 190, alignment: .trailing)
    }

    private var modelSubtitle: String {
        switch state.config.engine.active {
        case "phonon": return "Phonon \(PhononEngine.modelName)"
        case "whisper": return "Whisper \(state.config.engine.whisper.model)"
        case "parakeet": return "Parakeet \(ParakeetEngine.modelName)"
        default: return "OpenAI-compatible server"
        }
    }

    @ViewBuilder
    private var modelControl: some View {
        let info = state.engines.first(where: \.active)
        HStack {
            Spacer(minLength: 0)
            if let progress = state.modelProgress {
                ProgressView(value: progress).frame(width: 150)
                Text("\(Int(progress * 100))%").monospacedDigit().foregroundStyle(.secondary)
            } else if let p = state.engineProgress, p.engine == info?.id {
                ProgressView().controlSize(.small)
                Text(p.phase.rawValue.capitalizedFirst).foregroundStyle(.secondary)
            } else if info == nil || info?.installed == true || info?.remote == true {
                Label(state.engineReady ? "Ready" : state.engineStatus.capitalizedFirst,
                      systemImage: state.engineReady ? "checkmark.circle.fill" : "hourglass")
                    .foregroundStyle(.secondary)
            } else {
                Button("Download") { state.downloadModel() }
            }
        }
        .frame(minWidth: 190, alignment: .trailing)
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
