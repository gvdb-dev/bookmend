import Foundation

/// The length an MP3 file states, in the Xing, Info or VBRI tag of its first frame, against its
/// frames. Players believe the tag. Files put together from several, one after the other, often
/// keep the tag of the first, and then play as if they ended with it.
struct MP3Length {
    let info: MP3Audio.InfoTag
    /// Bits per second of the first frame of sound.
    let bitrate: Int
    /// Seconds.
    let stated: Double
    let sound: Double

    /// The stated length when it is more than `QuickCheck.tolerance` from the sound, else nil. The
    /// file is read through only when what the tag states does not fit the size of the file.
    static func wrong(in f: ByteReader) throws -> MP3Length? {
        let outline = try MP3Audio.outline(f)
        guard let info = outline.info, let stated = outline.stated, !fits(outline, info, stated) else { return nil }
        let sound = try MP3Audio.soundDuration(f)
        guard abs(stated - sound) > QuickCheck.tolerance else { return nil }
        return MP3Length(info: info, bitrate: outline.bitrate, stated: stated, sound: sound)
    }

    private static func fits(_ outline: MP3Audio.Outline, _ info: MP3Audio.InfoTag, _ stated: Double) -> Bool {
        let bytes = Double(outline.sound.upperBound - info.frame.lowerBound)
        guard MP3Audio.possibleBitrates.contains(bytes * 8 / stated) else { return false }
        // The seconds of sound in the bytes the tag does not count, or counts and are not there.
        if let said = info.bytes, said > 0,
           abs(bytes - Double(said)) * stated / Double(said) > QuickCheck.tolerance { return false }
        // Info is the name for one bit rate all through, so the size alone gives the length. With
        // Xing the rate varies, and a wrong count of frames that could be true passes here.
        guard info.kind == .info else { return true }
        return abs(Double(outline.sound.count) * 8 / Double(outline.bitrate) - stated) <= QuickCheck.tolerance
    }

    var finding: Finding {
        var detail = "says \(Finding.clock(stated)), sound is \(Finding.clock(sound))"
        if sound < stated { detail += "; the end of the file may be missing" }
        return Finding(fault: .wrongLength, detail: detail, spans: [])
    }
}

extension MP3Audio {
    /// Seconds of sound, counted without keeping the frames, of which a long file has millions.
    /// Files put together from several can change their rate on the way, so each frame is counted
    /// at its own.
    static func soundDuration(_ f: ByteReader) throws -> Double {
        var counts: [UInt32: Int] = [:]
        try forEachFrame(f) { counts[$0 & rateBits, default: 0] += 1 }
        return counts.reduce(0) { $0 + Double($1.value) * seconds(ofFrame: $1.key) }
    }

    /// True when every frame is of the same length in time.
    var isOneRate: Bool {
        guard let first = frames.first else { return true }
        return frames.allSatisfy { $0.header & Self.rateBits == first.header & Self.rateBits }
    }

    /// True when the frames of sound are not all of one bit rate. The tags left at the joins of a
    /// file made of several are often in a frame of another rate, and do not count.
    func bitrateVaries(in f: ByteReader) throws -> Bool {
        guard let first = frames.first else { return false }
        return try frames.contains {
            try $0.header & 0xF000 != first.header & 0xF000 && !Self.holdsTag(f, frameAt: $0.offset)
        }
    }

    /// The version and the sample rate in a frame's header.
    private static let rateBits: UInt32 = 0x0018_0C00

    private static func seconds(ofFrame header: UInt32) -> Double {
        let version = Int(header >> 19) & 3
        let rate = [44100, 48000, 32000, 44100][Int(header >> 10) & 3] / (version == 3 ? 1 : version == 2 ? 2 : 4)
        return Double(version == 3 ? 1152 : 576) / Double(rate)
    }
}
