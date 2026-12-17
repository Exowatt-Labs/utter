import AVFoundation
import Foundation

/// 16 kHz mono float <-> WAV, for the file paths (`utter transcribe`, `dictate_file`,
/// `transcribe_file`) and the OpenAI-compatible upload.
extension AudioBuffer16k {
    /// Reads any audio file Core Audio understands (WAV, AIFF, CAF, M4A, ...) at any rate and
    /// channel count, and converts it to mono 16 kHz.
    public init(contentsOf url: URL) throws {
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch {
            throw UtterError.io("cannot read audio \(url.path): \(error.localizedDescription)")
        }
        let format = file.processingFormat                     // deinterleaved Float32
        guard file.length > 0 else {
            self.init(samples: [])
            return
        }
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw UtterError.io("cannot allocate audio buffer for \(url.path)")
        }
        do { try file.read(into: buf) } catch {
            throw UtterError.io("cannot read audio \(url.path): \(error.localizedDescription)")
        }
        guard let ch = buf.floatChannelData else { throw UtterError.io("no float samples in \(url.path)") }
        let n = Int(buf.frameLength), channels = Int(format.channelCount)
        var mono = Array(UnsafeBufferPointer(start: ch[0], count: n))
        if channels > 1 {
            for c in 1..<channels {
                let p = ch[c]
                for i in 0..<n { mono[i] += p[i] }
            }
            let k = 1 / Float(channels)
            for i in 0..<n { mono[i] *= k }
        }
        self.init(samples: try Self.resample(mono, from: format.sampleRate))
    }

    /// Parses WAV bytes (PCM 8/16/24/32-bit or 32/64-bit float, any rate and channel count) into
    /// mono 16 kHz.
    public init(wavData data: Data) throws {
        let b = [UInt8](data)
        guard b.count >= 12, b[0..<4].elementsEqual("RIFF".utf8), b[8..<12].elementsEqual("WAVE".utf8) else {
            throw UtterError.io("not a WAV file (no RIFF/WAVE header)")
        }
        func u16(_ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }

        var format = 0, channels = 0, rate = 0, bits = 0
        var payload: Range<Int>?
        var off = 12
        while off + 8 <= b.count {
            let id = String(decoding: b[off..<off + 4], as: UTF8.self)
            let size = u32(off + 4)
            let body = off + 8
            if id == "fmt " {
                guard size >= 16, body + 16 <= b.count else { throw UtterError.io("WAV fmt chunk too short") }
                format = u16(body); channels = u16(body + 2); rate = u32(body + 4); bits = u16(body + 14)
                if format == 0xFFFE, size >= 26, body + 26 <= b.count { format = u16(body + 24) }  // WAVE_FORMAT_EXTENSIBLE
            } else if id == "data" {
                payload = body..<min(body + size, b.count)    // tolerate a truncated recording
            }
            off = body + size + (size & 1)                    // chunks are word-aligned
        }
        guard let payload, channels > 0, rate > 0, bits > 0, bits % 8 == 0 else {
            throw UtterError.io("WAV has no usable fmt/data chunk")
        }
        let width = bits / 8, frameBytes = channels * width
        let read: (UnsafeRawPointer) -> Float
        switch (format, bits) {
        case (1, 8): read = { (Float($0.load(as: UInt8.self)) - 128) / 128 }
        case (1, 16): read = { Float(Int16(littleEndian: $0.loadUnaligned(as: Int16.self))) / 32768 }
        case (1, 24):
            read = {
                let v = Int32($0.load(as: UInt8.self)) | Int32($0.load(fromByteOffset: 1, as: UInt8.self)) << 8
                    | Int32($0.load(fromByteOffset: 2, as: Int8.self)) << 16
                return Float(v) / 8_388_608
            }
        case (1, 32): read = { Float(Int32(littleEndian: $0.loadUnaligned(as: Int32.self))) / 2_147_483_648 }
        case (3, 32): read = { $0.loadUnaligned(as: Float.self) }
        case (3, 64): read = { Float($0.loadUnaligned(as: Double.self)) }
        default: throw UtterError.io("unsupported WAV encoding (format \(format), \(bits)-bit)")
        }
        let frames = payload.count / frameBytes
        var mono = [Float](repeating: 0, count: frames)
        b.withUnsafeBytes { raw in
            let base = raw.baseAddress! + payload.lowerBound
            for f in 0..<frames {
                var sum: Float = 0
                for c in 0..<channels { sum += read(base + f * frameBytes + c * width) }
                mono[f] = sum / Float(channels)
            }
        }
        self.init(samples: try Self.resample(mono, from: Double(rate)))
    }

    /// 16-bit PCM mono WAV at 16 kHz (the OpenAI-compatible upload; also handy for saving clips).
    public func wavData() -> Data {
        let dataBytes = samples.count * 2
        var d = Data(capacity: 44 + dataBytes)
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + dataBytes))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); put(UInt32(16))
        put(UInt16(1)); put(UInt16(1))                                       // PCM, mono
        put(UInt32(Self.sampleRate)); put(UInt32(Self.sampleRate * 2)); put(UInt16(2)); put(UInt16(16))
        d.append(contentsOf: Array("data".utf8)); put(UInt32(dataBytes))
        let pcm = samples.map { Int16((Swift.max(-1, Swift.min(1, $0)) * 32767).rounded()).littleEndian }
        pcm.withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }

    /// Mono Float32 at `rate` -> 16 kHz, with AVAudioConverter.
    public static func resample(_ mono: [Float], from rate: Double) throws -> [Float] {
        let target = Double(sampleRate)
        if rate == target || mono.isEmpty { return mono }
        guard let inFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: target, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inFmt, to: outFmt),
              let input = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(mono.count))
        else { throw UtterError.io("cannot convert \(rate) Hz audio to 16 kHz") }
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        input.frameLength = AVAudioFrameCount(mono.count)
        mono.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: mono.count) }

        // Drain in chunks until the converter has flushed its tail after end of stream.
        let feed = OneShotInput(input)
        var out: [Float] = []
        out.reserveCapacity(Int(Double(mono.count) * target / rate) + 64)
        while true {
            guard let chunk = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: 8192) else {
                throw UtterError.io("cannot allocate audio buffer")
            }
            var err: NSError?
            let status = converter.convert(to: chunk, error: &err) { _, s in feed.next(s) }
            if status == .error { throw UtterError.io("audio conversion failed: \(err?.localizedDescription ?? "unknown")") }
            out.append(contentsOf: UnsafeBufferPointer(start: chunk.floatChannelData![0], count: Int(chunk.frameLength)))
            if status == .endOfStream || chunk.frameLength == 0 { break }
        }
        return out
    }
}

/// Hands the whole input to AVAudioConverter once, then reports end of stream so it flushes.
private final class OneShotInput: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?
    init(_ b: AVAudioPCMBuffer) { buffer = b }
    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        guard let b = buffer else {
            status.pointee = .endOfStream
            return nil
        }
        buffer = nil
        status.pointee = .haveData
        return b
    }
}
