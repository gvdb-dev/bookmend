import Foundation

/// The album tag of a file: MP4 `©alb`, ID3v2.3 and 2.4 `TALB`.
public enum Album {
    /// The album, trimmed. Nil when the file has none, it is empty, or the tags cannot be read.
    /// Never throws.
    public static func read(_ url: URL) -> String? {
        guard let f = try? MappedFile(url) else { return nil }
        let text: String?
        if (try? f.u32(at: 0)).map({ $0 >> 8 == 0x49_4433 }) == true {
            text = try? id3(f)
        } else {
            text = try? mp4(f)
        }
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func mp4(_ f: MappedFile) throws -> String? {
        guard let ilst = try TrackNumbers.ilst(f) else { return nil }
        for item in try Boxes.children(of: ilst.body, in: f) where try f.u32(at: item.start + 4) == 0xA961_6C62 {
            guard let data = try Boxes.child("data", of: item, in: f), data.body.count > 8 else { continue }
            // Version and flags, a locale, then the text.
            let bytes = try f.bytes((data.body.lowerBound + 8)..<data.body.upperBound)
            return String(data: bytes, encoding: .utf8)
        }
        return nil
    }

    private static func id3(_ f: MappedFile) throws -> String? {
        try TrackNumbers.id3Frames(f).first(where: { $0.id == "TALB" }).map { TrackNumbers.decodeText($0.body) }
    }
}
