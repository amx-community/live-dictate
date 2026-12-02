import AVFoundation
import Foundation

public let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1,
                                        interleaved: false)!

/// Splits an arbitrary sample stream into fixed-size packets (20 ms = 320 at 16 kHz).
public struct Packetizer {
    public let size: Int
    private var pending: [Float] = []

    public init(size: Int) {
        precondition(size > 0)
        self.size = size
        pending.reserveCapacity(size * 4)
    }

    /// Appends samples and returns every complete packet, in order.
    public mutating func append(_ samples: [Float]) -> [[Float]] {
        pending.append(contentsOf: samples)
        var out: [[Float]] = []
        var offset = 0
        while pending.count - offset >= size {
            out.append(Array(pending[offset..<offset + size]))
            offset += size
        }
        if offset > 0 { pending.removeFirst(offset) }
        return out
    }

    /// The incomplete remainder (fewer than `size` samples), and clears it.
    public mutating func flush() -> [Float] {
        defer { pending.removeAll(keepingCapacity: true) }
        return pending
    }

    public var pendingCount: Int { pending.count }
}

/// Converts buffers of any PCM format to 16 kHz mono Float32, statefully
/// (AVAudioConverter keeps its resampler history across calls).
public final class MonoResampler {
    private let converter: AVAudioConverter
    private let input: AVAudioFormat

    public init(from input: AVAudioFormat) throws {
        guard let c = AVAudioConverter(from: input, to: targetFormat) else {
            throw ConfigError("cannot convert \(input) to 16 kHz mono")
        }
        // Mono downmix: average channels rather than take channel 0.
        if input.channelCount > 1 {
            c.downmix = true
        }
        converter = c
        self.input = input
    }

    public func convert(_ buffer: AVAudioPCMBuffer, endOfStream: Bool = false) throws -> [Float] {
        let ratio = targetFormat.sampleRate / input.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return [] }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error { throw error ?? ConfigError("audio conversion failed") }
        guard let ch = out.floatChannelData, out.frameLength > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength)))
    }
}

public enum AudioFileDecoder {
    /// Decodes any file AVFoundation reads (wav, m4a/aac, mp3, aiff, caf, flac)
    /// to 16 kHz mono Float32.
    public static func decode(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let resampler = try MonoResampler(from: format)
        var samples: [Float] = []
        samples.reserveCapacity(Int(Double(file.length) * 16_000 / format.sampleRate) + 1024)
        let block: AVAudioFrameCount = 65_536
        while file.framePosition < file.length {
            guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: block) else { break }
            try file.read(into: buf, frameCount: block)
            if buf.frameLength == 0 { break }
            let last = file.framePosition >= file.length
            samples += try resampler.convert(buf, endOfStream: last)
        }
        return samples
    }
}
