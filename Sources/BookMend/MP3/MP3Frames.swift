import Foundation

public enum MP3Error: Error, Equatable {
    case notLayer3
    case noFrames
}

public struct MP3Frame {
    /// Where the frame begins in the file.
    public let offset: Int
    /// Header, side info and main data, padding included.
    public let size: Int
    public let header: UInt32
    public let mainDataBegin: Int
    public let sideInfoSize: Int
    public let hasCRC: Bool
    /// Seconds from the first audio frame.
    public let time: Double
}

/// The Layer III frames of an MP3 file, found by walking the headers.
public struct MP3Audio {
    /// Audio frames; the Xing/Info/VBRI frame is left out.
    public let frames: [MP3Frame]
    /// Bytes after the ID3v2 tag that are not part of any frame (an ID3v1 tag at the end excepted).
    public let junk: [Range<Int>]
    public let sampleRate: Int
    public let channels: Int

    public init(_ url: URL) throws {
        try self.init(ByteReader(url))
    }

    /// As `init(_:)`, from a file already open.
    init(_ f: ByteReader) throws { self = try Self.scan(f) }

    private struct Header {
        let raw: UInt32
        let version: Int  // 3 = MPEG-1, 2 = MPEG-2, 0 = MPEG-2.5
        let length: Int
        let sampleRate: Int
        let samples: Int
        let mono: Bool
        let hasCRC: Bool
        var sideInfoSize: Int {
            version == 3 ? (mono ? 17 : 32) : (mono ? 9 : 17)
        }
    }

    private enum Parsed {
        case layer3(Header)
        case otherLayer
        case none
    }

    private static let bitratesV1 = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
    private static let bitratesV2 = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
    private static let ratesV1 = [44100, 48000, 32000]

    private static func parse(_ f: ByteReader, at pos: Int) throws -> Parsed {
        guard let raw = try f.u32(orNilAt: pos) else { return .none }
        return parse(raw)
    }

    private static func parse(_ raw: UInt32) -> Parsed {
        guard raw & 0xFFE0_0000 == 0xFFE0_0000 else { return .none }
        let version = Int(raw >> 19) & 3
        let layer = Int(raw >> 17) & 3
        let bitrateIndex = Int(raw >> 12) & 15
        let rateIndex = Int(raw >> 10) & 3
        guard version != 1, layer != 0, bitrateIndex != 0, bitrateIndex != 15, rateIndex != 3 else { return .none }
        guard layer == 1 else { return .otherLayer }
        let mpeg1 = version == 3
        let bitrate = (mpeg1 ? bitratesV1 : bitratesV2)[bitrateIndex] * 1000
        let rate = ratesV1[rateIndex] / (version == 3 ? 1 : version == 2 ? 2 : 4)
        let padding = Int(raw >> 9) & 1
        let length = (mpeg1 ? 144 : 72) * bitrate / rate + padding
        return .layer3(Header(
            raw: raw, version: version, length: length, sampleRate: rate,
            samples: mpeg1 ? 1152 : 576, mono: (raw >> 6) & 3 == 3, hasCRC: (raw >> 16) & 1 == 0))
    }

    private static func layer3(_ f: ByteReader, at pos: Int) throws -> Header? {
        if case .layer3(let h) = try parse(f, at: pos) { return h }
        return nil
    }

    /// Length of an ID3v2 tag at `pos` (0 if there is none).
    private static func id3v2Length(_ f: ByteReader, at pos: Int) throws -> Int {
        guard pos <= f.count - 10, let magic = try f.u32(orNilAt: pos), magic >> 8 == 0x4944_33,
              let flags = try f.u8(orNilAt: pos + 5) else { return 0 }
        var size = 0
        for i in 6..<10 {
            guard let b = try f.u8(orNilAt: pos + i), b < 0x80 else { return 0 }
            size = size << 7 | Int(b)
        }
        return min(10 + size + (flags & 0x10 != 0 ? 10 : 0), f.count - pos)
    }

    private static func le32(_ f: ByteReader, at: Int) throws -> Int? {
        try f.u32(orNilAt: at).map { Int($0.byteSwapped) }
    }

    /// Length of an APEv2 tag whose header starts at `pos` (0 if there is none).
    private static func apeHeaderLength(_ f: ByteReader, at pos: Int) throws -> Int {
        guard try f.u64(orNilAt: pos) == 0x4150_4554_4147_4558, let size = try le32(f, at: pos + 12) else { return 0 }
        return min(32 + size, f.count - pos)
    }

    /// Start of an APEv2 tag whose footer ends at `end` (nil if there is none).
    private static func apeStart(_ f: ByteReader, endingAt end: Int) throws -> Int? {
        guard end >= 32, try f.u64(orNilAt: end - 32) == 0x4150_4554_4147_4558,
              let tagSize = try le32(f, at: end - 32 + 12), let flags = try le32(f, at: end - 32 + 20),
              tagSize >= 32, tagSize <= end else { return nil }
        let start = end - tagSize - (flags & 0x8000_0000 != 0 ? 32 : 0)
        return start >= 0 ? start : nil
    }

    /// The first bits of the side info: 9 in MPEG-1, 8 in the others.
    private static func mainDataBegin(_ f: ByteReader, _ h: Header, at pos: Int) throws -> Int {
        let side = pos + 4 + (h.hasCRC ? 2 : 0)
        return h.version == 3 ? Int((try f.u16(orNilAt: side) ?? 0) >> 7) : Int(try f.u8(orNilAt: side) ?? 0)
    }

    private static func isXing(_ f: ByteReader, _ h: Header, at pos: Int) throws -> Bool {
        let after = pos + 4 + h.sideInfoSize
        for at in [after, after + 2] {
            if let tag = try f.u32(orNilAt: at), tag == 0x5869_6E67 || tag == 0x496E_666F { return true }
        }
        return try f.u32(orNilAt: pos + 36) == 0x5642_5249
    }

    private static func scan(_ f: ByteReader) throws -> MP3Audio {
        let start = try id3v2Length(f, at: 0)
        // Tags at the end are not audio and not damage: ID3v1, the 227-byte TAG+ block
        // before it, and an APEv2 tag (before or after those).
        var end = f.count
        var stripped = true
        while stripped, end > start {
            stripped = false
            if end - start >= 128, let v1 = try f.u32(orNilAt: end - 128), v1 >> 8 == 0x54_4147 {
                end -= 128
                stripped = true
            } else if end - start >= 227, let plus = try f.u32(orNilAt: end - 227), plus == 0x5441_472B {
                end -= 227
                stripped = true
            } else if let a = try apeStart(f, endingAt: end), a >= start {
                end = a
                stripped = true
            }
        }
        var pos = start
        var found: [(pos: Int, header: Header, mainDataBegin: Int)] = []
        var junk: [Range<Int>] = []
        var junkStart: Int?
        var sawOtherLayer = false
        var previous: (end: Int, header: Header)?

        while pos < end {
            // A tag in the middle of the stream: skip it, and it ends any junk before it.
            let raw = try f.u32(orNilAt: pos) ?? 0 // too near the end for a frame or a tag
            let tag = try raw >> 8 == 0x49_4433 ? id3v2Length(f, at: pos) : raw == 0x4150_4554 ? apeHeaderLength(f, at: pos) : 0
            if tag > 0 {
                if let s = junkStart { junk.append(s..<pos); junkStart = nil }
                pos = min(pos + tag, end)
                continue
            }
            switch parse(raw) {
            case .layer3(let h) where pos + h.length <= end:
                let next = pos + h.length
                // Accepted when it ends the audio, continues an established stream, or is
                // followed by another header of the same stream. Continuing needs the same
                // version, rate, protection bit and mono/stereo as the previous frame.
                let continues = previous.map {
                    $0.end == pos && $0.header.sampleRate == h.sampleRate && $0.header.version == h.version
                        && $0.header.hasCRC == h.hasCRC && $0.header.mono == h.mono
                } ?? false
                func followed() throws -> Bool {
                    try layer3(f, at: next).map { $0.sampleRate == h.sampleRate && $0.version == h.version } ?? false
                }
                if try next == end || continues || followed() {
                    if let s = junkStart { junk.append(s..<pos); junkStart = nil }
                    try found.append((pos, h, mainDataBegin(f, h, at: pos)))
                    previous = (next, h)
                    pos = next
                    continue
                }
            case .otherLayer:
                sawOtherLayer = true
            default:
                break
            }
            if junkStart == nil { junkStart = pos }
            pos += 1
        }
        if let s = junkStart { junk.append(s..<end) }

        guard !found.isEmpty else { throw sawOtherLayer ? MP3Error.notLayer3 : MP3Error.noFrames }
        var audio = found
        if try isXing(f, found[0].header, at: found[0].pos) { audio.removeFirst() }
        guard let first = audio.first else { throw MP3Error.noFrames }
        let h = first.header
        let frames = audio.enumerated().map { i, item in
            MP3Frame(
                offset: item.pos, size: item.header.length, header: item.header.raw,
                mainDataBegin: item.mainDataBegin, sideInfoSize: item.header.sideInfoSize,
                hasCRC: item.header.hasCRC, time: Double(i * h.samples) / Double(h.sampleRate))
        }
        return MP3Audio(frames: frames, junk: junk, sampleRate: h.sampleRate, channels: h.mono ? 1 : 2)
    }

    private init(frames: [MP3Frame], junk: [Range<Int>], sampleRate: Int, channels: Int) {
        self.frames = frames
        self.junk = junk
        self.sampleRate = sampleRate
        self.channels = channels
    }
}
