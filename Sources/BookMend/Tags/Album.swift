import Foundation

/// The album tag of a file: MP4 `©alb`, ID3v2.3 and 2.4 `TALB`.
public enum Album {
    /// The album, trimmed. Nil when the file has none, it is empty, or the tags cannot be read.
    /// Never throws.
    public static func read(_ url: URL) -> String? { (try? tag(of: url)) ?? nil }

    /// As `read`, but an error in reading the file is thrown: then it is not known whether the
    /// file has an album. Nil is for a file without one, or with tags that make no sense.
    static func tag(of url: URL) throws -> String? {
        let f = try ByteReader(url)
        let text = try ifWellFormed { try TrackNumbers.startsWithID3(f) ? id3(f) : mp4(f) }
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func mp4(_ f: ByteReader) throws -> String? {
        guard let ilst = try TrackNumbers.ilst(f) else { return nil }
        for item in try Boxes.children(of: ilst.body, in: f) where try f.u32(at: item.start + 4) == 0xA961_6C62 {
            guard let data = try Boxes.child("data", of: item, in: f), data.body.count > 8 else { continue }
            // Version and flags, a locale, then the text.
            let bytes = try f.bytes((data.body.lowerBound + 8)..<data.body.upperBound)
            return String(data: bytes, encoding: .utf8)
        }
        return nil
    }

    private static func id3(_ f: ByteReader) throws -> String? {
        try TrackNumbers.id3Frames(f).first(where: { $0.id == "TALB" }).map { TrackNumbers.decodeText($0.body) }
    }
}
