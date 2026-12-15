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
        let f = try MappedFile(url)
        self = try Self.scan(f)
    }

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

    private static func parse(_ f: MappedFile, at pos: Int) -> Parsed {
        guard pos >= 0, pos <= f.count - 4, let raw = try? f.u32(at: pos) else { return .none }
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

    private static func layer3(_ f: MappedFile, at pos: Int) -> Header? {
        if case .layer3(let h) = parse(f, at: pos) { return h }
        return nil
    }

    /// Length of an ID3v2 tag at the front (0 if none).
    private static func tagLength(_ f: MappedFile) throws -> Int {
        guard f.count >= 10, try f.u32(at: 0) >> 8 == 0x4944_33 else { return 0 }
        var size = 0
        for i in 6..<10 {
            let b = Int(try f.u8(at: i))
            guard b < 0x80 else { return 0 }
            size = size << 7 | b
        }
        let footer = (try f.u8(at: 5)) & 0x10 != 0 ? 10 : 0
        return min(10 + size + footer, f.count)
    }

    private static func isXing(_ f: MappedFile, _ h: Header, at pos: Int) -> Bool {
        let after = pos + 4 + h.sideInfoSize
        for at in [after, after + 2] {
            if let tag = try? f.u32(at: at), tag == 0x5869_6E67 || tag == 0x496E_666F { return true }
        }
        if let tag = try? f.u32(at: pos + 36), tag == 0x5642_5249 { return true }
        return false
    }

    private static func scan(_ f: MappedFile) throws -> MP3Audio {
        let start = try tagLength(f)
        // An ID3v1 tag at the very end is not damage.
        var end = f.count
        if end - start >= 128, let v1 = try? f.u32(at: end - 128), v1 >> 8 == 0x54_4147 {
            end -= 128
        }
        var pos = start
        var found: [(pos: Int, header: Header)] = []
        var junk: [Range<Int>] = []
        var junkStart: Int?
        var sawOtherLayer = false
        var previous: (end: Int, header: Header)?

        while pos < end {
            switch parse(f, at: pos) {
            case .layer3(let h) where pos + h.length <= end:
                let next = pos + h.length
                // Accepted when it ends the file, continues an established stream, or is
                // followed by another header of the same stream.
                let continues = previous.map { $0.end == pos && $0.header.sampleRate == h.sampleRate && $0.header.version == h.version } ?? false
                let followed = layer3(f, at: next).map { $0.sampleRate == h.sampleRate && $0.version == h.version } ?? false
                if next == end || continues || followed {
                    if let s = junkStart { junk.append(s..<pos); junkStart = nil }
                    found.append((pos, h))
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
        if isXing(f, found[0].header, at: found[0].pos) { audio.removeFirst() }
        guard let first = audio.first else { throw MP3Error.noFrames }
        let h = first.header
        let frames = audio.enumerated().map { i, item in
            let side = item.pos + 4 + (item.header.hasCRC ? 2 : 0)
            let begin: Int
            if item.header.version == 3 {
                begin = Int(((try? f.u16(at: side)) ?? 0) >> 7)
            } else {
                begin = Int((try? f.u8(at: side)) ?? 0)
            }
            return MP3Frame(
                offset: item.pos, size: item.header.length, header: item.header.raw,
                mainDataBegin: begin, sideInfoSize: item.header.sideInfoSize,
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
