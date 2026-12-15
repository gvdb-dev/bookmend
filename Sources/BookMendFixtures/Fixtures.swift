import AVFoundation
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
