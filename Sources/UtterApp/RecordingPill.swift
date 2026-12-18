// Adapted from Parrot (https://github.com/humanitas-labs/parrot), RecordingOverlay.swift.
// Copyright (c) 2026 Humanitas Labs. MIT License; see THIRD_PARTY_NOTICES.md.

import AppKit
import SwiftUI

/// A small click-through pill near the bottom center of the active screen:
/// a level meter while recording (with the words so far, live dictation),
/// settling dots while transcribing, or one line of text. A non-activating panel, so it never takes focus from the
/// field the text is going into.
@MainActor
final class RecordingPill {
    enum State: Equatable {
        case hidden
        case recording(latched: Bool)
        case transcribing
        case message(String)
    }

    static let messageDuration: TimeInterval = 3
    static let animation: TimeInterval = 0.25
    /// Wider than the pill so a message fits; transparent and click-through.
    private static let panelSize = NSSize(width: 720, height: 60)
    /// Characters of live text shown; the start scrolls off.
    static let liveCharacters = 80

    private var panel: NSPanel?
    private let model = PillModel()
    private var generation = 0
    var enabled = true

    init() {}

    func show(_ state: State) {
        generation += 1
        guard enabled || isMessage(state) else { return }
        let panel = ensurePanel()
        if case .recording = state, model.state == .hidden || model.state == .transcribing {
            model.reset()
        }
        if !panel.isVisible {
            position(panel)
            panel.orderFrontRegardless()
            // Lay out hidden first so the appearance animates.
            DispatchQueue.main.async { [model] in model.state = state }
        } else {
            model.state = state
        }
    }

    func hide() {
        generation += 1
        model.state = .hidden
        let panel = self.panel
        let model = self.model
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.animation) {
            MainActor.assumeIsolated {
                if model.state == .hidden { panel?.orderOut(nil) }
            }
        }
    }

    /// The live dictation so far, while recording; its last `liveCharacters`.
    func showLive(_ text: String) {
        guard enabled, panel?.isVisible == true else { return }
        let tail = text.count > Self.liveCharacters ? "…" + text.suffix(Self.liveCharacters - 1) : text
        if model.liveText != tail { model.liveText = tail }
    }

    /// One line for a few seconds. Never transcript text.
    func flash(_ text: String) {
        show(.message(text))
        let shown = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.messageDuration) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == shown else { return }
                self.hide()
            }
        }
    }

    /// From the audio thread.
    nonisolated func pushLevel(_ level: Float) {
        Task { @MainActor in self.model.push(level) }
    }

    private func isMessage(_ state: State) -> Bool {
        if case .message = state { return true }
        return false
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: PillView(model: model))
        host.sizingOptions = []
        host.frame = panel.contentView?.bounds ?? .zero
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
        self.panel = panel
        return panel
    }

    private func position(_ panel: NSPanel) {
        // The screen with the mouse is the one the user is looking at.
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: visible.midX - panel.frame.width / 2, y: visible.minY + 24))
    }
}

@MainActor
final class PillModel: ObservableObject {
    static let bars = 7
    private static let envelope: [Float] = [0.5, 0.75, 0.92, 1.0, 0.92, 0.75, 0.5]
    /// The bars move about ten times a second; faster looks twitchy.
    private static let refresh: TimeInterval = 0.08

    @Published var state: RecordingPill.State = .hidden
    @Published var levels: [Float] = Array(repeating: 0, count: bars)
    @Published var liveText = ""

    private var power: Float = 0
    private var count = 0
    private var last: TimeInterval = 0

    func reset() {
        liveText = ""
        power = 0
        count = 0
        levels = Array(repeating: 0, count: Self.bars)
    }

    func push(_ level: Float) {
        power += level * level
        count += 1
        let now = ProcessInfo.processInfo.systemUptime
        guard now - last >= Self.refresh, count > 0 else { return }
        let rms = (power / Float(count)).squareRoot()
        power = 0
        count = 0
        last = now
        let shaped = min(1, sqrt(max(0, rms)) * 3.2)
        levels = (0..<Self.bars).map { shaped * Self.envelope[$0] * Float.random(in: 0.8...1) }
    }
}

private struct PillView: View {
    @ObservedObject var model: PillModel

    var body: some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(
                Capsule()
                    .fill(Color(white: 0.08).opacity(0.92))
                    .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
            )
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
            .scaleEffect(model.state == .hidden ? 0.6 : 1)
            .opacity(model.state == .hidden ? 0 : 1)
            .animation(.easeOut(duration: RecordingPill.animation), value: model.state)
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .hidden, .recording, .transcribing:
            HStack(spacing: 8) {
                if case .recording(let latched) = model.state {
                    Circle()
                        .fill(Color(nsColor: .systemRed))
                        .frame(width: 6, height: 6)
                        .opacity(latched ? 1 : 0.85)
                }
                Meter(levels: model.levels, transcribing: model.state == .transcribing)
                    .frame(width: 58, height: 18)
                if !model.liveText.isEmpty {
                    Text(model.liveText)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(white: 0.92))
                        .lineLimit(1)
                        .fixedSize()
                }
            }
        case .message(let text):
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(white: 0.92))
                .lineLimit(1)
                .fixedSize()
                .frame(height: 18)
        }
    }
}

private struct Meter: View {
    let levels: [Float]
    let transcribing: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !transcribing)) { context in
            GeometryReader { geo in
                HStack(alignment: .center, spacing: 4) {
                    ForEach(levels.indices, id: \.self) { i in
                        Capsule()
                            .fill(Color(white: 0.88))
                            .frame(width: 3, height: height(i, geo.size.height, context.date))
                            .animation(.easeOut(duration: 0.08), value: levels[i])
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
    }

    /// Recording: each bar follows the level. Transcribing: a slow wave
    /// runs across short bars, so it reads as working, not listening.
    private func height(_ i: Int, _ full: CGFloat, _ date: Date) -> CGFloat {
        if transcribing {
            let t = date.timeIntervalSinceReferenceDate * 5 - Double(i) * 0.7
            return full * (0.2 + 0.18 * CGFloat((sin(t) + 1) / 2))
        }
        return max(0.12, CGFloat(levels[i])) * full
    }
}
