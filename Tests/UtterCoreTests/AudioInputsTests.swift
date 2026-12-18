import Foundation
import Testing
@testable import UtterCore

@Suite struct AudioInputsTests {
    static let devices = [
        AudioInput(id: 137, uid: "80-C3-BA-85-18-CF:input", name: "MOMENTUM 4", channels: 1, sampleRate: 16000, isDefault: true),
        AudioInput(id: 96, uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", channels: 1, sampleRate: 48000, isDefault: false),
        AudioInput(id: 50, uid: "AppleUSBAudioEngine:Blue:Yeti", name: "Yeti Stereo Microphone", channels: 2, sampleRate: 48000, isDefault: false),
    ]

    @Test func defaultSpellings() {
        for p in ["", "  ", "default", "Default", "system default", "system"] {
            #expect(AudioInputs.isDefault(p))
            #expect(AudioInputs.match(p, in: Self.devices) == nil)
        }
        #expect(!AudioInputs.isDefault("Yeti"))
    }

    @Test func matchesUIDThenNameThenPart() {
        #expect(AudioInputs.match("BuiltInMicrophoneDevice", in: Self.devices)?.id == 96)
        #expect(AudioInputs.match("macbook pro microphone", in: Self.devices)?.id == 96)
        #expect(AudioInputs.match("yeti", in: Self.devices)?.id == 50)
        #expect(AudioInputs.match(" MOMENTUM 4 ", in: Self.devices)?.id == 137)
        #expect(AudioInputs.match("AirPods", in: Self.devices) == nil)
    }

    @Test func resolveFallsBackToDefaultWhenChosenIsMissing() {
        let chosen = AudioInputs.resolve("Yeti Stereo Microphone", devices: Self.devices)
        #expect(chosen.device?.id == 50 && !chosen.chosenMissing && !chosen.usingDefault)
        let missing = AudioInputs.resolve("AirPods Pro", devices: Self.devices)
        #expect(missing.device?.id == 137 && missing.chosenMissing && missing.usingDefault)
        let system = AudioInputs.resolve("", devices: Self.devices)
        #expect(system.device?.id == 137 && !system.chosenMissing && system.usingDefault)
        #expect(AudioInputs.resolve("", devices: []).device == nil)
    }

    @Test func configKeyDefaultsToSystemDefault() throws {
        var c = Config()
        #expect(c.audio.inputDevice == "")
        try c.set("audio.inputDevice", "Yeti Stereo Microphone")
        #expect(c.audio.inputDevice == "Yeti Stereo Microphone")
        let old = try ConfigStore.decode(Data(#"{"hotkey": {"key": "fn"}}"#.utf8))
        #expect(old.audio.inputDevice == "")
    }
}
