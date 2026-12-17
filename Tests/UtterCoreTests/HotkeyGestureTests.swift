import Testing
@testable import UtterCore

@Suite struct HotkeyGestureTests {
    private func gesture(_ mode: HotkeyGesture.Mode) -> HotkeyGesture {
        HotkeyGesture(mode: mode, holdThreshold: 0.3)
    }

    @Test func hybridHoldIsPushToTalk() {
        var g = gesture(.hybrid)
        #expect(g.handle(.keyDown(othersHeld: false), at: 0) == .start)
        #expect(g.isRecording)
        #expect(g.handle(.keyUp, at: 1.2) == .stop)
        #expect(!g.isRecording)
    }

    @Test func hybridTapLatchesThenNextTapStops() {
        var g = gesture(.hybrid)
        #expect(g.handle(.keyDown(othersHeld: false), at: 0) == .start)
        #expect(g.handle(.keyUp, at: 0.1) == .latched)
        #expect(g.isRecording)
        // Speaking with the key up: nothing happens.
        #expect(g.handle(.otherKey, at: 2) == nil)
        #expect(g.isRecording)
        // Next tap stops on its release.
        #expect(g.handle(.keyDown(othersHeld: false), at: 5) == nil)
        #expect(g.isRecording)
        #expect(g.handle(.keyUp, at: 5.1) == .stop)
        #expect(!g.isRecording)
    }

    @Test func hybridLongSecondPressStillStops() {
        var g = gesture(.hybrid)
        _ = g.handle(.keyDown(othersHeld: false), at: 0)
        _ = g.handle(.keyUp, at: 0.1)
        _ = g.handle(.keyDown(othersHeld: false), at: 3)
        #expect(g.handle(.keyUp, at: 4) == .stop)
    }

    @Test func exactlyThresholdCountsAsHold() {
        var g = gesture(.hybrid)
        _ = g.handle(.keyDown(othersHeld: false), at: 0)
        #expect(g.handle(.keyUp, at: 0.3) == .stop)
    }

    @Test func holdModeQuickTapCancels() {
        var g = gesture(.hold)
        #expect(g.handle(.keyDown(othersHeld: false), at: 0) == .start)
        #expect(g.handle(.keyUp, at: 0.1) == .cancel)
        #expect(!g.isRecording)
    }

    @Test func holdModeHoldStops() {
        var g = gesture(.hold)
        _ = g.handle(.keyDown(othersHeld: false), at: 0)
        #expect(g.handle(.keyUp, at: 2) == .stop)
    }

    @Test func toggleModeLatchesEvenAfterLongHold() {
        var g = gesture(.toggle)
        _ = g.handle(.keyDown(othersHeld: false), at: 0)
        #expect(g.handle(.keyUp, at: 2) == .latched)
        _ = g.handle(.keyDown(othersHeld: false), at: 4)
        #expect(g.handle(.keyUp, at: 4.05) == .stop)
    }

    @Test func shortcutOnHotkeyCancelsAndIgnoresRelease() {
        var g = gesture(.hybrid)
        #expect(g.handle(.keyDown(othersHeld: false), at: 0) == .start)
        // Right Option + E: a character, not a dictation.
        #expect(g.handle(.otherKey, at: 0.05) == .cancel)
        #expect(!g.isRecording)
        #expect(g.handle(.keyUp, at: 0.1) == nil)
        #expect(!g.isRecording)
        // The next clean press records again.
        #expect(g.handle(.keyDown(othersHeld: false), at: 1) == .start)
    }

    @Test func pressWithOtherModifierHeldIsIgnored() {
        var g = gesture(.hybrid)
        #expect(g.handle(.keyDown(othersHeld: true), at: 0) == nil)
        #expect(!g.isRecording)
        #expect(g.handle(.keyUp, at: 0.1) == nil)
        #expect(!g.isRecording)
    }

    @Test func shortcutWhileLatchedKeepsRecording() {
        var g = gesture(.hybrid)
        _ = g.handle(.keyDown(othersHeld: false), at: 0)
        _ = g.handle(.keyUp, at: 0.1)
        // ⌥E typed mid-dictation.
        #expect(g.handle(.keyDown(othersHeld: false), at: 1) == nil)
        #expect(g.handle(.otherKey, at: 1.05) == nil)
        #expect(g.handle(.keyUp, at: 1.1) == nil)
        #expect(g.isRecording)
        // A chord pressed with another modifier first also leaves it alone.
        #expect(g.handle(.keyDown(othersHeld: true), at: 2) == nil)
        #expect(g.handle(.keyUp, at: 2.1) == nil)
        #expect(g.isRecording)
        // A clean tap still stops it.
        _ = g.handle(.keyDown(othersHeld: false), at: 3)
        #expect(g.handle(.keyUp, at: 3.1) == .stop)
    }

    @Test func escapeCancelsInEveryRecordingPhase() {
        var held = gesture(.hybrid)
        _ = held.handle(.keyDown(othersHeld: false), at: 0)
        #expect(held.handle(.escape, at: 0.5) == .cancel)
        #expect(held.handle(.keyUp, at: 1) == nil)
        #expect(!held.isRecording)

        var latched = gesture(.hybrid)
        _ = latched.handle(.keyDown(othersHeld: false), at: 0)
        _ = latched.handle(.keyUp, at: 0.1)
        #expect(latched.handle(.escape, at: 2) == .cancel)
        #expect(!latched.isRecording)

        var idle = gesture(.hybrid)
        #expect(idle.handle(.escape, at: 0) == nil)
    }

    @Test func commandsStartStopToggleCancel() {
        var g = gesture(.hybrid)
        #expect(g.handle(.commandStart, at: 0) == .start)
        #expect(g.handle(.commandStart, at: 0.1) == nil)
        #expect(g.handle(.commandStop, at: 1) == .stop)
        #expect(g.handle(.commandStop, at: 1.1) == nil)
        #expect(g.handle(.commandToggle, at: 2) == .start)
        #expect(g.handle(.commandToggle, at: 3) == .stop)
        #expect(g.handle(.commandToggle, at: 4) == .start)
        #expect(g.handle(.commandCancel, at: 5) == .cancel)
        #expect(g.handle(.commandCancel, at: 6) == nil)
    }

    @Test func commandStopWhileKeyHeldIgnoresTheRelease() {
        var g = gesture(.hybrid)
        _ = g.handle(.keyDown(othersHeld: false), at: 0)
        #expect(g.handle(.commandStop, at: 1) == .stop)
        #expect(g.handle(.keyUp, at: 2) == nil)
        #expect(!g.isRecording)
    }

    @Test func resetCancelsARecording() {
        var g = gesture(.hybrid)
        _ = g.handle(.keyDown(othersHeld: false), at: 0)
        #expect(g.reset() == .cancel)
        #expect(!g.isRecording)
        #expect(g.reset() == nil)
    }
}

@Suite struct HotkeyBindingTests {
    @Test func parsesModifierKeys() throws {
        #expect(try HotkeyBinding(parsing: "right_option") == .modifier(.rightOption))
        #expect(try HotkeyBinding(parsing: " Right_Option ") == .modifier(.rightOption))
        #expect(try HotkeyBinding(parsing: "fn") == .modifier(.fn))
        #expect(try HotkeyBinding(parsing: "left_command") == .modifier(.leftCommand))
        #expect(try HotkeyBinding(parsing: "left_shift") == .modifier(.leftShift))
        #expect(ModifierKey.rightOption.keyCode == 61)
        #expect(ModifierKey(keyCode: 62) == .rightControl)
    }

    @Test func everyModifierKeyHasABinding() throws {
        for name in HotkeySpec.modifierKeys {
            #expect(try HotkeyBinding(parsing: name).configString == name)
        }
        #expect(Set(ModifierKey.allCases.map(\.rawValue)) == Set(HotkeySpec.modifierKeys))
    }

    @Test func everyChordKeyHasAKeyCode() throws {
        for key in HotkeySpec.chordKeys {
            let binding = try HotkeyBinding(parsing: "ctrl+\(key)")
            #expect(binding.configString == "ctrl+\(key)")
        }
    }

    @Test func parsesChordsAndRoundTrips() throws {
        let b = try HotkeyBinding(parsing: "ctrl+opt+space")
        #expect(b == .chord(.init(keyCode: 49, modifiers: [.control, .option])))
        #expect(b.configString == "ctrl+opt+space")
        #expect(b.displayName == "⌃⌥Space")
        // Config order (HotkeySpec): ctrl, opt, cmd, shift. Display order: ⌃⌥⇧⌘.
        let d = try HotkeyBinding(parsing: "cmd + shift + D")
        #expect(d.configString == "cmd+shift+d")
        #expect(d.configString == (try HotkeySpec.parse("cmd + shift + D")).description)
        #expect(d.displayName == "⇧⌘D")
    }

    @Test func recorderKeysAreCheckedLikeTheConfig() throws {
        #expect(try HotkeyBinding(recordedKeyCode: 49, modifiers: [.control, .option]).configString == "ctrl+opt+space")
        #expect(try HotkeyBinding(recordedKeyCode: 27, modifiers: [.command]).configString == "cmd+minus")
        // A key with no config name (Home) and a bare key are both refused.
        #expect(throws: HotkeyBinding.ParseError.unsupportedKey(115)) { try HotkeyBinding(recordedKeyCode: 115, modifiers: [.control]) }
        #expect(throws: (any Error).self) { try HotkeyBinding(recordedKeyCode: 0, modifiers: []) }
    }

    @Test func rejectsWhatTheConfigRejects() {
        for bad in ["", "a", "ctrl+esc", "hyper+a", "ctrl+"] {
            #expect(throws: (any Error).self) { try HotkeyBinding(parsing: bad) }
        }
    }

    @Test func carbonFlags() throws {
        guard case .chord(let c) = try HotkeyBinding(parsing: "ctrl+opt+cmd+shift+k") else {
            Issue.record("not a chord")
            return
        }
        #expect(c.modifiers.carbonFlags == (256 | 512 | 2048 | 4096))
    }
}

@Suite struct ModifierInputTests {
    private let alt: UInt64 = 0x80000, cmd: UInt64 = 0x100000, fnFlag: UInt64 = 0x800000

    @Test func rightOptionPressAndRelease() {
        #expect(HotkeyGesture.modifierInput(keyCode: 61, flags: alt, key: .rightOption, held: false) == .keyDown(othersHeld: false))
        #expect(HotkeyGesture.modifierInput(keyCode: 61, flags: 0, key: .rightOption, held: true) == .keyUp)
    }

    @Test func leftOptionDoesNotTriggerRightOption() {
        #expect(HotkeyGesture.modifierInput(keyCode: 58, flags: alt, key: .rightOption, held: false) == nil)
    }

    @Test func pressWithCommandHeldIsAChord() {
        #expect(HotkeyGesture.modifierInput(keyCode: 61, flags: alt | cmd, key: .rightOption, held: false) == .keyDown(othersHeld: true))
    }

    @Test func otherModifierWhileHeldIsAShortcut() {
        #expect(HotkeyGesture.modifierInput(keyCode: 55, flags: alt | cmd, key: .rightOption, held: true) == .otherKey)
    }

    @Test func releaseOfOurSideWhileOtherSideHolds() {
        // Left Option still down keeps the shared flag set.
        #expect(HotkeyGesture.modifierInput(keyCode: 61, flags: alt, key: .rightOption, held: true) == .keyUp)
    }

    @Test func fnMatchesByFlag() {
        #expect(HotkeyGesture.modifierInput(keyCode: 63, flags: fnFlag, key: .fn, held: false) == .keyDown(othersHeld: false))
        #expect(HotkeyGesture.modifierInput(keyCode: 63, flags: 0, key: .fn, held: true) == .keyUp)
    }
}
