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
        /// Bits per second.
        let bitrate: Int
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
            raw: raw, version: version, length: length, bitrate: bitrate, sampleRate: rate,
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

    /// The Xing, Info or VBRI tag a frame holds in place of sound.
    struct InfoTag {
        enum Kind { case xing, info, vbri }
        let kind: Kind
        /// The frame that holds it, and where in the file the tag itself begins.
        let frame: Range<Int>
        let at: Int
        /// The number of frames it states, itself left out, and of bytes; nil when it states none.
        var frames: Int?
        var bytes: Int?
        /// Where the count of frames, the count of bytes and the 100 places to seek to are, in a
        /// Xing or Info tag that has them.
        var framesAt: Int?
        var bytesAt: Int?
        var seekAt: Int?
        /// What an encoder adds after a tag with every field in it (36 bytes, a checksum last).
        var encoderAt: Int?
    }

    static func holdsTag(_ f: ByteReader, frameAt pos: Int) throws -> Bool {
        guard let h = try layer3(f, at: pos) else { return false }
        return try infoTag(f, h, at: pos) != nil
    }

    /// Nil for a frame of sound.
    private static func infoTag(_ f: ByteReader, _ h: Header, at pos: Int) throws -> InfoTag? {
        let frame = pos..<(pos + h.length)
        let after = pos + 4 + h.sideInfoSize
        for at in [after, after + 2] {
            guard let name = try f.u32(orNilAt: at), name == 0x5869_6E67 || name == 0x496E_666F else { continue }
            var tag = InfoTag(kind: name == 0x5869_6E67 ? .xing : .info, frame: frame, at: at)
            // Flags for the fields that are there, then the fields in this order.
            guard let flags = try f.u32(orNilAt: at + 4) else { return tag }
            var next = at + 8
            func field(_ flag: UInt32, _ size: Int) -> Int? {
                guard flags & flag != 0 else { return nil }
                defer { next += size }
                return next + size <= frame.upperBound ? next : nil
            }
            tag.framesAt = field(1, 4)
            tag.bytesAt = field(2, 4)
            tag.seekAt = field(4, 100)
            _ = field(8, 4)
            if flags & 15 == 15, next + 36 <= frame.upperBound { tag.encoderAt = next }
            tag.frames = try tag.framesAt.flatMap { try f.u32(orNilAt: $0).map(Int.init) }
            tag.bytes = try tag.bytesAt.flatMap { try f.u32(orNilAt: $0).map(Int.init) }
            return tag
        }
        // Version, delay and quality (2 bytes each), the bytes of sound, then the frames.
        if try f.u32(orNilAt: pos + 36) == 0x5642_5249 {
            var tag = InfoTag(kind: .vbri, frame: frame, at: pos + 36)
            tag.bytes = try f.u32(orNilAt: pos + 36 + 10).map(Int.init)
            tag.frames = try f.u32(orNilAt: pos + 36 + 14).map(Int.init)
            return tag
        }
        return nil
    }

    /// Start of an ID3v2 tag whose footer ends at `end` (nil if there is none).
    private static func id3v2Start(_ f: ByteReader, endingAt end: Int) throws -> Int? {
        guard end >= 20, let magic = try f.u32(orNilAt: end - 10), magic >> 8 == 0x33_4449 else { return nil }  // "3DI"
        var size = 0
        for i in 6..<10 {
            guard let b = try f.u8(orNilAt: end - 10 + i), b < 0x80 else { return nil }
            size = size << 7 | Int(b)
        }
        // The size counts neither the header nor the footer.
        let start = end - 20 - size
        guard start >= 0, try id3v2Length(f, at: start) == end - start else { return nil }
        return start
    }

    /// The bytes between the tags at the two ends of the file. Tags at the end are not audio and
    /// not damage: ID3v1, the 227-byte TAG+ block before it, and an APEv2 tag or an ID3v2 tag with
    /// a footer (before or after those).
    private static func betweenTags(_ f: ByteReader) throws -> Range<Int> {
        let start = try id3v2Length(f, at: 0)
        var end = f.count
        while end > start {
            if end - start >= 128, let v1 = try f.u32(orNilAt: end - 128), v1 >> 8 == 0x54_4147 {
                end -= 128
            } else if end - start >= 227, let plus = try f.u32(orNilAt: end - 227), plus == 0x5441_472B {
                end -= 227
            } else if let a = try apeStart(f, endingAt: end), a >= start {
                end = a
            } else if let t = try id3v2Start(f, endingAt: end), t >= start {
                end = t
            } else {
                break
            }
        }
        return start..<end
    }

    /// The walk from frame to frame, which `scan` makes to the end and `outline` only begins.
    private struct Walk {
        let f: ByteReader
        let end: Int
        var pos: Int
        /// The junk passed so far; `junkStart` is where junk that has not ended yet begins.
        var junk: [Range<Int>] = []
        var junkStart: Int?
        var sawOtherLayer = false
        var previous: (end: Int, header: Header)?

        init(_ f: ByteReader, _ range: Range<Int>) {
            self.f = f
            pos = range.lowerBound
            end = range.upperBound
        }

        /// The next frame, the one with a Xing, Info or VBRI tag too. Nil at the end.
        mutating func next() throws -> (pos: Int, header: Header)? {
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
                        defer { pos = next }
                        previous = (next, h)
                        return (pos, h)
                    }
                case .otherLayer:
                    sawOtherLayer = true
                default:
                    break
                }
                if junkStart == nil { junkStart = pos }
                pos += 1
            }
            if let s = junkStart { junk.append(s..<end); junkStart = nil }
            return nil
        }

        /// Why there is no sound, when no frame was found.
        var nothingFound: MP3Error { sawOtherLayer ? .notLayer3 : .noFrames }
    }

    /// Hands over the header of each frame a scan finds, and throws the same errors.
    static func forEachFrame(_ f: ByteReader, _ body: (UInt32) -> Void) throws {
        var walk = Walk(f, try betweenTags(f))
        guard let start = try walk.next() else { throw walk.nothingFound }
        if try infoTag(f, start.header, at: start.pos) == nil { body(start.header.raw) }
        while let found = try walk.next() { body(found.header.raw) }
    }

    private static func scan(_ f: ByteReader) throws -> MP3Audio {
        var walk = Walk(f, try betweenTags(f))
        guard let start = try walk.next() else { throw walk.nothingFound }
        var audio: [(pos: Int, header: Header, mainDataBegin: Int)] = []
        func add(_ found: (pos: Int, header: Header)) throws {
            try audio.append((found.pos, found.header, mainDataBegin(f, found.header, at: found.pos)))
        }
        if try infoTag(f, start.header, at: start.pos) == nil { try add(start) }
        while let found = try walk.next() { try add(found) }
        guard let first = audio.first else { throw MP3Error.noFrames }
        let h = first.header
        let frames = audio.enumerated().map { i, item in
            MP3Frame(
                offset: item.pos, size: item.header.length, header: item.header.raw,
                mainDataBegin: item.mainDataBegin, sideInfoSize: item.header.sideInfoSize,
                hasCRC: item.header.hasCRC, time: Double(i * h.samples) / Double(h.sampleRate))
        }
        return MP3Audio(frames: frames, junk: walk.junk, sampleRate: h.sampleRate, channels: h.mono ? 1 : 2)
    }

    /// What the tags and the first frames tell of an MP3 file, without a walk through it.
    struct Outline {
        let sampleRate: Int
        let channels: Int
        /// From the first frame of sound to the tags at the end. Junk and tags among the frames,
        /// which a scan leaves out, are in it.
        let sound: Range<Int>
        /// Seconds: from the frame count a Xing, Info or VBRI tag states, else from the size of the
        /// sound and the first frame's bit rate.
        let duration: Double
        /// False when `duration` is from the bit rate. With a varying rate it can then be wrong by
        /// many times: a book can open with a quiet frame of a tenth of the rate of the rest.
        let statesDuration: Bool
        /// The tag in the first frame, and the seconds its count of frames comes to, true or not.
        /// Nil without a tag, and for a tag with no count.
        let info: InfoTag?
        let stated: Double?
        /// Bits per second of the first frame of sound.
        let bitrate: Int
    }

    /// Bits per second a whole Layer III file can come to.
    static let possibleBitrates = 8_000.0...330_000.0

    /// Finds the same first frame as a scan, and throws the same error when there is none.
    static func outline(_ f: ByteReader) throws -> Outline {
        let range = try betweenTags(f)
        var walk = Walk(f, range)
        guard var first = try walk.next() else { throw walk.nothingFound }
        let info = try infoTag(f, first.header, at: first.pos)
        if info != nil {
            guard let next = try walk.next() else { throw MP3Error.noFrames }
            first = next
        }
        let h = first.header
        let sound = first.pos..<range.upperBound
        let bits = Double(sound.count) * 8
        var duration = bits / Double(h.bitrate)
        var states = false
        var stated: Double?
        // A count that gives a bit rate no Layer III file has is wrong.
        if let frames = info?.frames, frames > 0 {
            let seconds = Double(frames) * Double(h.samples) / Double(h.sampleRate)
            if possibleBitrates.contains(bits / seconds) { (duration, states) = (seconds, true) }
            stated = seconds
        }
        return Outline(sampleRate: h.sampleRate, channels: h.mono ? 1 : 2, sound: sound, duration: duration,
                       statesDuration: states, info: info, stated: stated, bitrate: h.bitrate)
    }

    private init(frames: [MP3Frame], junk: [Range<Int>], sampleRate: Int, channels: Int) {
        self.frames = frames
        self.junk = junk
        self.sampleRate = sampleRate
        self.channels = channels
    }
}
