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

extension Fixtures {
    /// Size of the ID3v2 tag at the front of `makeMP3`, header included.
    public static let mp3TagSize = 1010

    /// A silent MPEG-1 Layer III stream built by hand (macOS has no MP3 encoder): an ID3v2.4
    /// tag, then `frames` frames of 128 kbit/s at 44.1 kHz, mono (header FF FB 90 C4, 417 bytes,
    /// 418 with the padding bit). All-zero side info and main data decode as silence.
    /// `mainDataBegin` gives chosen frames a `main_data_begin` (the first 9 bits of the side
    /// info); `stereo` uses channel mode 00 (32-byte side info) instead of mono; `junkAfter` puts that many zero bytes after chosen frames.
    public static func makeMP3(frames: Int, mainDataBegin: [Int: Int] = [:], junkAfter: [Int: Int] = [:], stereo: Bool = false) -> Data {
        var out = Data("ID3".utf8)
        out.append(contentsOf: [0x04, 0x00, 0x00])
        let body = mp3TagSize - 10
        out.append(contentsOf: [0, 0, UInt8((body >> 7) & 0x7f), UInt8(body & 0x7f)])
        out.append(Data(count: body))
        func total(_ n: Int) -> Int { 144 * 128_000 * n / 44_100 }
        for i in 0..<frames {
            let size = total(i + 1) - total(i)
            var frame = Data([0xFF, 0xFB, size > 417 ? 0x92 : 0x90, stereo ? 0x04 : 0xC4])
            frame.append(Data(count: size - 4))
            if let begin = mainDataBegin[i] {
                frame[4] = UInt8((begin >> 1) & 0xFF)
                frame[5] = UInt8((begin & 1) << 7)
            }
            out.append(frame)
            if let junk = junkAfter[i] { out.append(Data(count: junk)) }
        }
        return out
    }
}
