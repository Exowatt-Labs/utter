import CoreAudio
import Foundation

/// A microphone (any Core Audio device with input channels), as the Sound settings show it.
public struct AudioInput: Codable, Sendable, Equatable {
    public var id: UInt32
    /// Core Audio's persistent device UID (stable across reconnects for most devices).
    public var uid: String
    public var name: String
    public var channels: UInt32
    public var sampleRate: Double
    /// The system default input right now.
    public var isDefault: Bool

    public init(id: UInt32, uid: String, name: String, channels: UInt32, sampleRate: Double, isDefault: Bool) {
        self.id = id
        self.uid = uid
        self.name = name
        self.channels = channels
        self.sampleRate = sampleRate
        self.isDefault = isDefault
    }
}

/// The microphones on this Mac, and which one `audio.inputDevice` picks.
///
/// `audio.inputDevice` is empty (or `default`) for the system default input, or a device name or
/// UID. Matching is: UID, then the exact name (case-insensitive), then the first name that
/// contains it. A chosen microphone that is not connected falls back to the system default.
public enum AudioInputs {
    /// What the running app captures from; set from `audio.inputDevice` (the app sets it on
    /// launch and on every config change).
    public static var preference: String {
        get { lock.withLock { _preference } }
        set { lock.withLock { _preference = newValue } }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _preference = ""

    /// True for "", "default" and "system default": follow the system default input.
    public static func isDefault(_ preference: String) -> Bool {
        let p = preference.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return p.isEmpty || p == "default" || p == "system default" || p == "system"
    }

    /// The device `preference` names among `devices`, or nil (default, or not connected).
    public static func match(_ preference: String, in devices: [AudioInput]) -> AudioInput? {
        guard !isDefault(preference) else { return nil }
        let p = preference.trimmingCharacters(in: .whitespacesAndNewlines)
        if let d = devices.first(where: { $0.uid == p }) { return d }
        if let d = devices.first(where: { $0.name.caseInsensitiveCompare(p) == .orderedSame }) { return d }
        return devices.first { $0.name.range(of: p, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    /// Every device with input channels, default first, then by name.
    public static func list() -> [AudioInput] {
        let defaultID = defaultInputID()
        return allDeviceIDs().compactMap { id -> AudioInput? in
            let channels = inputChannels(id)
            guard channels > 0 else { return nil }
            return AudioInput(id: id, uid: string(id, kAudioDevicePropertyDeviceUID) ?? "",
                              name: string(id, kAudioObjectPropertyName) ?? "Device \(id)",
                              channels: channels, sampleRate: nominalSampleRate(id), isDefault: id == defaultID)
        }
        .sorted { ($0.isDefault ? 0 : 1, $0.name.lowercased()) < ($1.isDefault ? 0 : 1, $1.name.lowercased()) }
    }

    /// What capture uses for `preference` now.
    public struct Resolution: Sendable, Equatable {
        /// The device to record from; nil when the Mac has no input at all.
        public var device: AudioInput?
        /// A microphone was chosen but is not connected, so the default is used.
        public var chosenMissing: Bool
        /// Following the system default (by choice or because the chosen one is missing).
        public var usingDefault: Bool
    }

    public static func resolve(_ preference: String, devices: [AudioInput]? = nil) -> Resolution {
        let devices = devices ?? list()
        let fallback = devices.first(where: \.isDefault)
        if isDefault(preference) { return Resolution(device: fallback, chosenMissing: false, usingDefault: true) }
        if let d = match(preference, in: devices) { return Resolution(device: d, chosenMissing: false, usingDefault: d.isDefault) }
        return Resolution(device: fallback, chosenMissing: true, usingDefault: true)
    }

    /// The device id capture should bind for `preference`: the chosen device if connected, else
    /// the system default.
    public static func selectedID(for preference: String) -> UInt32? {
        if !isDefault(preference), let d = match(preference, in: list()) { return d.id }
        return defaultInputID()
    }

    /// One line for status: `MacBook Pro Microphone (system default)`, `Yeti (chosen)`,
    /// `Yeti not connected; using MacBook Pro Microphone`.
    public static func describe(_ preference: String) -> String {
        let r = resolve(preference)
        let name = r.device?.name ?? "no microphone"
        if r.chosenMissing { return "\(preference) not connected; using \(name) (system default)" }
        if isDefault(preference) { return "\(name) (system default)" }
        return name
    }

    // MARK: - Core Audio

    public static func defaultInputID() -> UInt32? {
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        guard status == noErr, id != kAudioObjectUnknown else { return nil }
        return id
    }

    static func allDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
              let s = value?.takeRetainedValue() else { return nil }
        return s as String
    }

    static func nominalSampleRate(_ id: AudioDeviceID) -> Double {
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &rate) == noErr else { return 0 }
        return rate
    }

    static func inputChannels(_ id: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, list) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(list).reduce(0) { $0 + $1.mNumberChannels }
    }
}
