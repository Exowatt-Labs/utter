import Foundation
import Testing
@testable import UtterCore

/// An in-memory pasteboard that counts changes like NSPasteboard.
private final class FakePasteboard: PasteboardAccess {
    var items: [[PasteboardRepresentation]] = []
    var changeCount = 0

    func snapshot() -> PasteboardSnapshot { PasteboardSnapshot(items: items) }

    func restore(_ snapshot: PasteboardSnapshot) {
        items = snapshot.items
        changeCount += 1
    }

    func write(_ text: String, markers: [String]) {
        items = [[PasteboardRepresentation(type: "public.utf8-plain-text", data: Data(text.utf8))]
            + markers.map { PasteboardRepresentation(type: $0, data: Data()) }]
        changeCount += 1
    }

    /// What another app copying something does.
    func userCopies(_ text: String) { write(text, markers: []) }

    var text: String? {
        items.first?.first(where: { $0.type == "public.utf8-plain-text" }).map { String(decoding: $0.data, as: UTF8.self) }
    }
}

/// Collects scheduled restores so a test runs them when it wants.
private final class ManualScheduler {
    var pending: [(TimeInterval, () -> Void)] = []
    func schedule(_ delay: TimeInterval, _ work: @escaping () -> Void) { pending.append((delay, work)) }
    func runAll() {
        let work = pending
        pending = []
        work.forEach { $0.1() }
    }
}

@Suite struct PasteboardSessionTests {
    private func make() -> (FakePasteboard, ManualScheduler, PasteboardSession, () -> Int) {
        let pb = FakePasteboard()
        let scheduler = ManualScheduler()
        var pastes = 0
        let session = PasteboardSession(pasteboard: pb, postPaste: { pastes += 1 }, schedule: scheduler.schedule)
        return (pb, scheduler, session, { pastes })
    }

    @Test func restoresEveryItemAfterTheDelay() {
        let (pb, scheduler, session, pastes) = make()
        let image = PasteboardRepresentation(type: "public.png", data: Data([1, 2, 3]))
        let rtf = PasteboardRepresentation(type: "public.rtf", data: Data("{rtf}".utf8))
        pb.items = [[image], [rtf]]
        let original = pb.snapshot()

        session.paste("hello world", restoreAfter: 0.4)
        #expect(pb.text == "hello world")
        #expect(pb.items[0].contains { $0.type == "org.nspasteboard.TransientType" })
        #expect(pastes() == 1)
        #expect(scheduler.pending.first?.0 == 0.4)
        #expect(session.isRestorePending)

        scheduler.runAll()
        #expect(pb.snapshot() == original)
        #expect(!session.isRestorePending)
    }

    @Test func doesNotRestoreOverANewerCopy() {
        let (pb, scheduler, session, _) = make()
        pb.userCopies("user clipboard")
        session.paste("dictated", restoreAfter: 0.4)
        pb.userCopies("copied during the window")
        scheduler.runAll()
        #expect(pb.text == "copied during the window")
    }

    @Test func secondPasteKeepsTheFirstSnapshot() {
        let (pb, scheduler, session, pastes) = make()
        pb.userCopies("mine")
        session.paste("one", restoreAfter: 0.4)
        session.paste("two", restoreAfter: 0.4)
        #expect(pastes() == 2)
        scheduler.runAll()
        // Only the latest restore runs, and it brings back the user's text.
        #expect(pb.text == "mine")
    }

    @Test func noRestoreLeavesTextOnClipboard() {
        let (pb, scheduler, session, pastes) = make()
        pb.userCopies("mine")
        session.paste("keep me", restoreAfter: nil)
        #expect(pastes() == 1)
        #expect(scheduler.pending.isEmpty)
        #expect(pb.text == "keep me")
    }

    @Test func copyCancelsAPendingRestore() {
        let (pb, scheduler, session, _) = make()
        pb.userCopies("mine")
        session.paste("pasted", restoreAfter: 0.4)
        session.copy("copied from history")
        scheduler.runAll()
        #expect(pb.text == "copied from history")
    }

    @Test func emptyClipboardRestoresEmpty() {
        let (pb, scheduler, session, _) = make()
        session.paste("x", restoreAfter: 0.4)
        scheduler.runAll()
        #expect(pb.items.isEmpty)
    }
}
