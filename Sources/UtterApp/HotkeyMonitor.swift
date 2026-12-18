// Event-tap handling adapted from Parrot (https://github.com/humanitas-labs/parrot), HotkeyMonitor.swift.
// Copyright (c) 2026 Humanitas Labs. MIT License; see THIRD_PARTY_NOTICES.md.

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import UtterCore

/// Watches the configured hotkey and reports raw edges as
/// `HotkeyGesture.Input`s; the controller's `HotkeyGesture` decides what they mean.
///
/// - A modifier on its own (`right_option`) is seen through a listen-only
///   `CGEventTap` on `flagsChanged`, matched by key code because left and
///   right share one flag bit. The tap also listens to `keyDown`, only to
///   notice that another key went down while the hotkey is held (Right
///   Option + E is a character, not a dictation) and for Esc. Key codes are
///   compared and dropped at once; nothing is logged or kept.
/// - A chord (`ctrl+opt+space`) is a Carbon `RegisterEventHotKey`, which
///   needs no permission.
/// - While recording, Esc is also registered as a Carbon hotkey so it cancels
///   even without the tap, and is not passed on to the focused app.
///
/// The tap needs Input Monitoring (or Accessibility). It is created only once
/// one is granted, so launching never triggers a system prompt; until then
/// `health` says what is missing and a timer re-checks.
@MainActor
final class HotkeyMonitor {
    enum Health: Equatable {
        case ok
        /// The tap needs Input Monitoring or Accessibility.
        case needsPermission
        /// macOS disabled the tap and re-enabling did not stick.
        case tapDisabled
    }

    /// Each raw edge, with the monotonic time it happened.
    var onInput: ((HotkeyGesture.Input, TimeInterval) -> Void)?
    var onHealthChange: ((Health) -> Void)?

    private(set) var binding: HotkeyBinding
    private(set) var health: Health = .needsPermission {
        didSet { if health != oldValue { onHealthChange?(health) } }
    }

    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var timer: Timer?
    /// The modifier hotkey is down, as far as the edges seen say.
    private var modifierDown = false
    /// While Settings records a new hotkey, edges are dropped.
    private var suspended = false

    private var chordRef: EventHotKeyRef?
    private var escapeRef: EventHotKeyRef?
    private var carbonHandler: EventHandlerRef?

    static let chordID: UInt32 = 1
    static let escapeID: UInt32 = 2
    private static let signature: OSType = 0x5554_5452 // 'UTTR'

    init(binding: HotkeyBinding) {
        self.binding = binding
    }

    func start() {
        installCarbonHandler()
        applyBinding()
        tryCreateTap()
        // Re-checks the grant until the tap exists, and keeps it enabled after.
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        removeTap()
        unregister(&chordRef)
        unregister(&escapeRef)
        if let carbonHandler { RemoveEventHandler(carbonHandler) }
        carbonHandler = nil
    }

    /// Rebinds live. The controller resets its gesture, cancelling a
    /// recording that the old key started.
    func setBinding(_ newBinding: HotkeyBinding) {
        guard newBinding != binding else { return }
        binding = newBinding
        modifierDown = false
        applyBinding()
    }

    /// Drops every edge while Settings records a new hotkey, so pressing the
    /// current one there does not start a dictation.
    func setSuspended(_ on: Bool) {
        suspended = on
        modifierDown = false
        if on { unregister(&chordRef) } else { applyBinding() }
    }

    /// Esc is a hotkey only while a recording runs.
    func setRecording(_ on: Bool) {
        if on {
            register(keyCode: UInt32(kVK_Escape), modifiers: 0, id: Self.escapeID, into: &escapeRef)
        } else {
            unregister(&escapeRef)
        }
    }

    // MARK: - Tap

    static var canListen: Bool { CGPreflightListenEventAccess() || AXIsProcessTrusted() }

    private func tick() {
        if tap == nil {
            tryCreateTap()
        } else if let tap, !CGEvent.tapIsEnabled(tap: tap) {
            reenable()
        }
    }

    private func tryCreateTap() {
        guard tap == nil else { return }
        guard Self.canListen else {
            health = .needsPermission
            return
        }
        let mask: CGEventMask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: hotkeyTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            health = .needsPermission
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.tapSource = source
        health = .ok
        Log.info("hotkey: event tap on")
    }

    private func removeTap() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        tap = nil
        tapSource = nil
    }

    fileprivate func reenable() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: true)
        health = CGEvent.tapIsEnabled(tap: tap) ? .ok : .tapDisabled
        // A release may have been missed while the tap was off.
        if modifierDown, case .modifier(let key) = binding {
            let flags = CGEventSource.flagsState(.combinedSessionState).rawValue
            if flags & key.flagMask == 0 {
                modifierDown = false
                emit(.keyUp)
            }
        }
    }

    fileprivate func handleTap(type: CGEventType, keyCode: Int64, flags: UInt64, time: TimeInterval) {
        guard !suspended else { return }
        if type == .keyDown {
            if keyCode == Int64(kVK_Escape) {
                emit(.escape, at: time)
            } else if modifierDown {
                emit(.otherKey, at: time)
            }
            return
        }
        guard type == .flagsChanged, case .modifier(let key) = binding else { return }
        if let input = HotkeyGesture.modifierInput(keyCode: keyCode, flags: flags, key: key, held: modifierDown) {
            switch input {
            case .keyDown: modifierDown = true
            case .keyUp: modifierDown = false
            default: break
            }
            emit(input, at: time)
        }
    }

    private func emit(_ input: HotkeyGesture.Input, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        onInput?(input, time)
    }

    // MARK: - Carbon

    private func applyBinding() {
        unregister(&chordRef)
        guard !suspended, case .chord(let chord) = binding else { return }
        register(keyCode: chord.keyCode, modifiers: chord.modifiers.carbonFlags, id: Self.chordID, into: &chordRef)
    }

    private func register(keyCode: UInt32, modifiers: UInt32, id: UInt32, into ref: inout EventHotKeyRef?) {
        guard ref == nil else { return }
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        if status != noErr {
            Log.warning("hotkey: RegisterEventHotKey(\(keyCode)) failed: \(status); another app may own it")
            ref = nil
        }
    }

    private func unregister(_ ref: inout EventHotKeyRef?) {
        if let r = ref { UnregisterEventHotKey(r) }
        ref = nil
    }

    private func installCarbonHandler() {
        guard carbonHandler == nil else { return }
        var types = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        InstallEventHandler(
            GetApplicationEventTarget(), carbonHotKeyCallback, types.count, &types,
            Unmanaged.passUnretained(self).toOpaque(), &carbonHandler
        )
    }

    fileprivate func handleCarbon(id: UInt32, pressed: Bool) {
        guard !suspended else { return }
        switch id {
        case Self.chordID:
            emit(pressed ? .keyDown(othersHeld: false) : .keyUp)
        case Self.escapeID:
            if pressed { emit(.escape) }
        default:
            break
        }
    }
}

private func hotkeyTapCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
    let time = ProcessInfo.processInfo.systemUptime
    // Return at once and work on the next main-loop turn: a slow callback
    // is what gets a tap disabled by timeout.
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        DispatchQueue.main.async { MainActor.assumeIsolated { monitor.reenable() } }
        return Unmanaged.passUnretained(event)
    }
    // Live dictation's own keystrokes are not the user pressing another key.
    if event.getIntegerValueField(.eventSourceUserData) == LiveTyper.marker { return Unmanaged.passUnretained(event) }
    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    let flags = event.flags.rawValue
    DispatchQueue.main.async {
        MainActor.assumeIsolated { monitor.handleTap(type: type, keyCode: keyCode, flags: flags, time: time) }
    }
    return Unmanaged.passUnretained(event)
}

private func carbonHotKeyCallback(
    _ next: EventHandlerCallRef?, _ event: EventRef?, _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
        nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID
    )
    guard status == noErr else { return status }
    let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
    let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(userData).takeUnretainedValue()
    MainActor.assumeIsolated { monitor.handleCarbon(id: hotKeyID.id, pressed: pressed) }
    return noErr
}
