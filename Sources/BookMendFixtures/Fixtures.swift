import AVFoundation
import BookMend
import Foundation

public enum Fixtures {
    /// Writes a quiet 440 Hz tone as AAC in an MPEG-4 container. A tone, not silence,
    /// so decoded silence can be told from real sound.
    public static func makeAAC(at url: URL, seconds: Double, sampleRate: Double = 44100, channels: Int = 2, heAAC: Bool = false) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: heAAC ? kAudioFormatMPEG4AAC_HE : kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: (heAAC ? 32_000 : 64_000) * channels,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels))!
        let chunk: AVAudioFrameCount = 4096
        let total = Int(seconds * sampleRate)
        var written = 0
        while written < total {
            let n = min(Int(chunk), total - written)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
            buffer.frameLength = AVAudioFrameCount(n)
            for c in 0..<channels {
                let p = buffer.floatChannelData![c]
                for i in 0..<n {
                    p[i] = 0.2 * Float(sin(2 * Double.pi * 440 * Double(written + i) / sampleRate))
                }
            }
            try file.write(from: buffer)
            written += n
        }
    }
}

extension Fixtures {
    /// Overwrites each packet in the range with 0xFF bytes, in place.
    public static func corrupt(_ url: URL, packets: Range<Int>) throws {
        let table = try MP4Audio(url).packets
        guard packets.lowerBound >= 0, packets.upperBound <= table.offsets.count else {
            throw MP4Error.malformed("packets \(packets)")
        }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        for i in packets {
            try handle.seek(toOffset: UInt64(table.offsets[i]))
            try handle.write(contentsOf: Data(repeating: 0xFF, count: table.sizes[i]))
        }
    }
}
