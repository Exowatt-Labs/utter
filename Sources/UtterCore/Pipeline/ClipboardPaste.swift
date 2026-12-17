// Adapted from Parrot (https://github.com/humanitas-labs/parrot), TextInjector.swift.
// Copyright (c) 2026 Humanitas Labs. MIT License; see THIRD_PARTY_NOTICES.md.

import Foundation

/// One representation (UTI type + bytes) of one pasteboard item.
public struct PasteboardRepresentation: Equatable, Sendable {
    public var type: String
    public var data: Data
    public init(type: String, data: Data) {
        self.type = type
        self.data = data
    }
}

/// Every representation of every item on a pasteboard, so text, images and
/// copied Finder files all come back after a paste.
public struct PasteboardSnapshot: Equatable, Sendable {
    public var items: [[PasteboardRepresentation]]
    public init(items: [[PasteboardRepresentation]]) { self.items = items }
}

/// The pasteboard operations a paste needs: `NSPasteboard` in the app, a fake
/// in tests.
public protocol PasteboardAccess: AnyObject {
    var changeCount: Int { get }
    func snapshot() -> PasteboardSnapshot
    func restore(_ snapshot: PasteboardSnapshot)
    /// Replaces the contents with `text`, plus an empty item of each marker type.
    func write(_ text: String, markers: [String])
}

/// Borrows the clipboard for one paste and gives it back.
///
/// `paste` saves the clipboard, writes the text, posts ⌘V and, after the
/// restore delay, puts the saved clipboard back, but only if nothing else
/// wrote the clipboard meanwhile (its `changeCount` is still ours), so a
/// copy the user made in that window wins. A second paste before the restore
/// keeps the first snapshot, so the user's own clipboard comes back, not an
/// earlier transcript.
public final class PasteboardSession {
    /// nspasteboard.org markers: clipboard managers skip these items.
    public static let transientMarkers = ["org.nspasteboard.TransientType", "org.nspasteboard.ConcealedType"]

    public typealias Schedule = (TimeInterval, @escaping () -> Void) -> Void

    private let pasteboard: PasteboardAccess
    private let postPaste: () -> Void
    private let schedule: Schedule

    /// The user's clipboard while a restore is pending.
    private var saved: PasteboardSnapshot?
    /// The change count right after our last write.
    private var ourChangeCount = 0
    /// Bumped on every write; only the latest scheduled restore runs.
    private var generation = 0

    public init(
        pasteboard: PasteboardAccess,
        postPaste: @escaping () -> Void,
        schedule: @escaping Schedule = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    ) {
        self.pasteboard = pasteboard
        self.postPaste = postPaste
        self.schedule = schedule
    }

    public var isRestorePending: Bool { saved != nil }

    /// Pastes `text`. With `restoreAfter` nil the text stays on the clipboard.
    public func paste(_ text: String, restoreAfter delay: TimeInterval?) {
        guard let delay else {
            copy(text)
            postPaste()
            return
        }
        if saved == nil {
            saved = pasteboard.snapshot()
        }
        pasteboard.write(text, markers: Self.transientMarkers)
        ourChangeCount = pasteboard.changeCount
        postPaste()
        generation += 1
        let current = generation
        schedule(delay) { [weak self] in
            self?.restore(ifGeneration: current)
        }
    }

    /// Puts `text` on the clipboard to stay. Drops any pending restore, which
    /// would otherwise overwrite it.
    public func copy(_ text: String) {
        saved = nil
        generation += 1
        pasteboard.write(text, markers: [])
        ourChangeCount = pasteboard.changeCount
    }

    private func restore(ifGeneration expected: Int) {
        guard expected == generation, let snapshot = saved else { return }
        saved = nil
        // Someone else wrote the clipboard after us: theirs wins.
        guard pasteboard.changeCount == ourChangeCount else { return }
        pasteboard.restore(snapshot)
    }
}
