// Adapted from Parrot (https://github.com/humanitas-labs/parrot), AudioCapture.swift,
// CaptureInput.swift, CaptureError.swift and MicrophoneAccess.swift.
// Copyright (c) 2026 Humanitas Labs. MIT License; see THIRD_PARTY_NOTICES.md.

import AVFoundation
import Foundation
import UtterCore

/// Where an input delivers what it captures. Called on the input's realtime thread.
struct InputSink {
    /// One buffer at the input's own format, the host time its first frame
    /// was captured, and the host time of the callback (`HostClock` ns).
    var deliver: (_ pcm: AVAudioPCMBuffer, _ firstFrame: UInt64, _ now: UInt64) -> Void
    /// The input route changed; the recording must be discarded.
    var routeChanged: () -> Void
    /// The input failed to produce a buffer it was due.
    var inputFailed: () -> Void
}

/// One way of running the microphone for a single recording.
protocol CaptureInput: AnyObject {
    func start(device: InputDevice, sink: InputSink) throws -> InputDevice
    func stop()
    func prepareIdle()
}


/// Why a recording could not start or produced nothing usable.
enum CaptureError: Error, CustomStringConvertible {
    case microphoneDenied
    case microphonePending
    case noInputDevice
    case invalidInputFormat(sampleRate: Double, channels: UInt32)
    case engineStartFailed(Error)
    case routeChanged

    /// One line for the pill.
    var userMessage: String {
        switch self {
        case .microphoneDenied: return "Microphone access is off for Utter"
        case .microphonePending: return "Allow microphone access, then try again"
        case .noInputDevice, .invalidInputFormat: return "No microphone available"
        case .engineStartFailed: return "Microphone failed to start"
        case .routeChanged: return "Microphone changed while recording"
        }
    }

    var description: String {
        switch self {
        case .invalidInputFormat(let rate, let channels): return "\(userMessage) (\(rate) Hz, \(channels) ch)"
        case .engineStartFailed(let error): return "\(userMessage) (\((error as NSError).domain) \((error as NSError).code))"
        default: return userMessage
        }
    }
}

enum MicrophoneAccess {
    /// Reading the status never prompts.
    static var status: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    /// Shows the system prompt only if the user has never answered it.
    static func requestIfUndetermined(then answered: (@Sendable (Bool) -> Void)? = nil) {
        guard status == .notDetermined else {
            answered?(status == .authorized)
            return
        }
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async { answered?(granted) }
        }
    }

    static func captureError(for status: AVAuthorizationStatus) -> CaptureError? {
        switch status {
        case .authorized: return nil
        case .denied, .restricted: return .microphoneDenied
        case .notDetermined: return .microphonePending
        @unknown default: return nil
        }
    }
}

/// Captures the default input between `start()` and `finish()` and returns
/// 16 kHz mono Float32.
///
/// The AUHAL unit is built and initialized ahead of the first press and kept
/// that way between presses, so a key-down only has to start it: the first
/// syllable is not lost, and the microphone (and its privacy indicator) is
/// off between dictations. A change of default device or format marks the
/// unit stale and the next press rebuilds it.
final class AudioCapture {
    static let targetSampleRate: Double = 16_000
    static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: targetSampleRate, channels: 1, interleaved: false
    )!

    /// RMS level (0…~1) of every buffer, on the audio thread.
    var onLevel: (@Sendable (Float) -> Void)?

    private(set) var lastStats: CaptureBuffer.Stats?
    private let input: CaptureInput
    private var recording = false
    private let converters = ConverterCache(targetFormat: AudioCapture.targetFormat)
    private let buffer = CaptureBuffer()

    init() {
        input = HALInput(keepsPrepared: true)
    }

    /// Builds the input ahead of the first press. A no-op until microphone
    /// access is granted; never prompts.
    func prewarm() {
        input.prepareIdle()
    }

    var isRecording: Bool { recording }

    /// The recording in progress, readable while it grows (live dictation).
    var liveSource: any LiveAudioSource { buffer }

    func start() throws {
        guard !recording else { return }
        let startedAt = HostClock.now()
        if let error = MicrophoneAccess.captureError(for: MicrophoneAccess.status) {
            MicrophoneAccess.requestIfUndetermined()
            throw error
        }
        let device = try InputDevice.current()
        converters.resetAll()
        buffer.reset(startedAt: startedAt)
        let buffer = self.buffer
        let sink = InputSink(
            deliver: Self.inputHandler(buffer: buffer, converters: converters, onLevel: onLevel),
            routeChanged: { buffer.markRouteChanged() },
            inputFailed: { buffer.recordInputFailure() }
        )
        do {
            _ = try input.start(device: device, sink: sink)
        } catch {
            _ = try? buffer.finish()
            throw error
        }
        recording = true
    }

    /// Stops and returns the samples. Throws `.routeChanged` rather than
    /// return a partial capture.
    func finish() throws -> [Float] {
        guard recording else { return [] }
        recording = false
        input.stop()
        converters.drain { buffer.appendTail($0) }
        lastStats = buffer.currentStats
        let samples = try buffer.finish()
        // Rebuild now if the device changed while idle, not on the next press.
        input.prepareIdle()
        return samples
    }

    /// Stops and discards.
    func cancel() {
        _ = try? finish()
    }

    static func inputHandler(
        buffer: CaptureBuffer,
        converters: ConverterCache,
        onLevel: (@Sendable (Float) -> Void)?
    ) -> (_ pcm: AVAudioPCMBuffer, _ firstFrame: UInt64, _ now: UInt64) -> Void {
        return { pcm, firstFrame, now in
            guard buffer.admit() else { return }
            buffer.noteInput(firstFrameAt: firstFrame, firstSoundAt: nil)
            let converted = converters.convert(pcm) { chunk in
                buffer.append(chunk, inputFrames: Int(pcm.frameLength), at: now)
                onLevel?(rms(chunk))
            }
            if !converted { buffer.recordConversionFailure() }
        }
    }
}

func rms<C: Collection>(_ samples: C) -> Float where C.Element == Float {
    guard !samples.isEmpty else { return 0 }
    var sum: Double = 0
    for s in samples { sum += Double(s * s) }
    return Float((sum / Double(samples.count)).squareRoot())
}
