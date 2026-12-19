import Foundation

public struct TrackNumber: Equatable, Sendable {
    public var track: Int?
    public var total: Int?
    public var disc: Int?

    public init(track: Int? = nil, total: Int? = nil, disc: Int? = nil) {
        self.track = track
        self.total = total
        self.disc = disc
    }
}

/// The track and disc numbers a file's tags give: MP4 `trkn` and `disk`, ID3v2.3 and 2.4
/// `TRCK` and `TPOS` ("3/12").
public enum TrackNumbers {
    /// A number above this is taken as unreadable, so a damaged tag cannot ask for a huge range.
    static let largest = 9999

    /// Empty fields for a file with no tags, or tags that cannot be read. Never throws.
    public static func read(_ url: URL) -> TrackNumber { (try? numbers(in: ByteReader(url))) ?? TrackNumber() }

    /// As `read`, but an error in reading the file is thrown: then it is not known which numbers
    /// the file has. Empty fields are for tags that are not there or make no sense.
    static func numbers(in f: ByteReader) throws -> TrackNumber {
        try ifWellFormed { try startsWithID3(f) ? id3(f) : mp4(f) } ?? TrackNumber()
    }

    static func startsWithID3(_ f: ByteReader) throws -> Bool { try f.u32(orNilAt: 0).map { $0 >> 8 == 0x49_4433 } ?? false }

    private static func valid(_ n: Int) -> Int? { n > 0 && n <= largest ? n : nil }

    // MARK: MP4

    /// The `ilst` box of an MP4 file, nil when the file has none.
    static func ilst(_ f: ByteReader) throws -> Box? {
        guard f.count >= 8, try f.u32(at: 4) == 0x6674_7970 else { return nil }
        guard let udta = try Boxes.find(["moov", "udta"], in: f),
              let meta = try Boxes.child("meta", of: udta, in: f), meta.body.count >= 4 else { return nil }
        let inside = (meta.body.lowerBound + 4)..<meta.body.upperBound
        return try Boxes.children(of: inside, in: f).first(where: { $0.type == "ilst" })
    }

    private static func mp4(_ f: ByteReader) throws -> TrackNumber {
        guard let ilst = try ilst(f) else { return TrackNumber() }
        var out = TrackNumber()
        for item in try Boxes.children(of: ilst.body, in: f) where item.type == "trkn" || item.type == "disk" {
            guard let data = try Boxes.child("data", of: item, in: f), data.body.count >= 8 else { continue }
            // Version and flags, a locale, then 16-bit values: reserved, number, total.
            let at = data.body.lowerBound + 8
            let available = data.body.upperBound - at
            guard available >= 4 else { continue }
            let number = valid(Int(try f.u16(at: at + 2)))
            let total = available >= 6 ? valid(Int(try f.u16(at: at + 4))) : nil
            if item.type == "trkn" {
                out.track = number
                out.total = total
            } else {
                out.disc = number
            }
        }
        return out
    }

    // MARK: ID3v2

    private static func id3(_ f: ByteReader) throws -> TrackNumber {
        var out = TrackNumber()
        for (id, body) in try id3Frames(f, ["TRCK", "TPOS"]) {
            let (number, total) = parse(decodeText(body))
            if id == "TRCK" {
                out.track = number
                out.total = total
            } else {
                out.disc = number
            }
        }
        return out
    }

    /// The frames with the `wanted` ids of an ID3v2.3 or 2.4 tag at the start of a file, as id and
    /// body, in order. The others, a cover picture among them, are passed over without being read.
    /// Empty for any other version.
    static func id3Frames(_ f: ByteReader, _ wanted: Set<String>) throws -> [(id: String, body: Data)] {
        guard f.count >= 10 else { return [] }
        let version = Int(try f.u8(at: 3))
        guard version == 3 || version == 4 else { return [] }
        let flags = try f.u8(at: 5)
        var size = 0
        for i in 6..<10 {
            let b = Int(try f.u8(at: i))
            guard b < 0x80 else { return [] }
            size = size << 7 | b
        }
        var tag = f
        var pos = 10
        var end = min(10 + size, f.count)
        if flags & 0x80 != 0 && version == 3 {
            tag = ByteReader(data: removeUnsynchronisation(try f.bytes(10..<end)))
            pos = 0
            end = tag.count
        }
        /// Four bytes as a size: syncsafe in 2.4, plain in 2.3.
        func number(at: Int) throws -> Int {
            let b = try tag.bytes(at..<(at + 4)).map { Int($0) }
            return version == 4 ? (b[0] << 21 | b[1] << 14 | b[2] << 7 | b[3]) : (b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3])
        }
        if flags & 0x40 != 0 {
            // An extended header: its size counts itself in 2.4, and not in 2.3.
            guard end - pos >= 4 else { return [] }
            pos += try number(at: pos) + (version == 4 ? 0 : 4)
        }
        var frames: [(id: String, body: Data)] = []
        while end - pos >= 10 {
            let idBytes = try tag.bytes(pos..<(pos + 4))
            guard idBytes.first != 0, idBytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) else { break }
            let frameSize = try number(at: pos + 4)
            let start = pos + 10
            guard frameSize <= end - start else { break }
            let id = String(decoding: idBytes, as: UTF8.self)
            if frameSize >= 1, wanted.contains(id) { frames.append((id, try tag.bytes(start..<(start + frameSize)))) }
            pos = start + frameSize
        }
        return frames
    }

    private static func removeUnsynchronisation(_ d: Data) -> Data {
        var out = Data()
        out.reserveCapacity(d.count)
        var previousFF = false
        for b in d {
            if previousFF && b == 0 { previousFF = false; continue }
            out.append(b)
            previousFF = b == 0xFF
        }
        return out
    }

    /// A text frame's body: an encoding byte, then the text.
    static func decodeText(_ body: Data) -> String {
        guard let encoding = body.first else { return "" }
        let text = body.dropFirst()
        let string: String?
        switch encoding {
        case 1: string = String(data: text, encoding: .utf16)
        case 2: string = String(data: text, encoding: .utf16BigEndian)
        case 3: string = String(data: text, encoding: .utf8)
        default: string = String(data: text, encoding: .isoLatin1)
        }
        return (string ?? "").replacingOccurrences(of: "\0", with: "").trimmingCharacters(in: .whitespaces)
    }

    /// "3/12" is 3 of 12; "3" is 3; anything else is nothing.
    private static func parse(_ text: String) -> (Int?, Int?) {
        let parts = text.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        func number(_ s: Substring?) -> Int? {
            guard let s, let n = Int(s.trimmingCharacters(in: .whitespaces)) else { return nil }
            return valid(n)
        }
        return (number(parts.first), parts.count > 1 ? number(parts[1]) : nil)
    }
}
