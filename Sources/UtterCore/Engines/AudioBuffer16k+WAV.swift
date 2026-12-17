import AVFoundation
import Foundation

extension AudioBuffer16k {
    /// Reads any audio file AVFoundation understands and converts it to mono 16 kHz.
    public init(contentsOf url: URL) throws {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw UtterError.io("cannot read audio \(url.path): \(error.localizedDescription)")
        }
        let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(Self.sampleRate), channels: 1, interleaved: false)!
        let source = file.processingFormat
        let frames = AVAudioFrameCount(file.length)
        guard frames > 0 else {
            self.init(samples: [])
            return
        }
        guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: frames) else {
            throw UtterError.io("cannot allocate audio buffer for \(url.path)")
        }
        try file.read(into: input)

        if source.sampleRate == target.sampleRate, source.channelCount == 1, source.commonFormat == .pcmFormatFloat32 {
            let p = input.floatChannelData![0]
            self.init(samples: Array(UnsafeBufferPointer(start: p, count: Int(input.frameLength))))
            return
        }

        guard let converter = AVAudioConverter(from: source, to: target) else {
            throw UtterError.io("cannot convert \(url.path) to 16 kHz mono")
        }
        let capacity = AVAudioFrameCount(Double(frames) * target.sampleRate / source.sampleRate) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            throw UtterError.io("cannot allocate audio buffer for \(url.path)")
        }
        var fed = false
        var convError: NSError?
        converter.convert(to: output, error: &convError) { _, status in
            if fed {
                status.pointee = .endOfStream
                return nil
            }
            fed = true
            status.pointee = .haveData
            return input
        }
        if let convError { throw UtterError.io("cannot convert \(url.path): \(convError.localizedDescription)") }
        let p = output.floatChannelData![0]
        self.init(samples: Array(UnsafeBufferPointer(start: p, count: Int(output.frameLength))))
    }

    /// 16-bit PCM WAV bytes (for OpenAI-compatible uploads and saving test clips).
    public func wavData() -> Data {
        let pcm = samples.map { Int16(max(-1, min(1, $0)) * Float(Int16.max)) }
        let dataBytes = UInt32(pcm.count * 2)
        var d = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36) + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
        put(UInt32(Self.sampleRate)); put(UInt32(Self.sampleRate * 2)); put(UInt16(2)); put(UInt16(16))
        d.append(contentsOf: Array("data".utf8)); put(dataBytes)
        pcm.withUnsafeBytes { raw in
            for s in raw.bindMemory(to: Int16.self) { put(s) }
        }
        return d
    }
}
