import Foundation

/// The fast check: reads the structure of a file and decodes nothing.
public enum QuickCheck {
    /// More than this many seconds between a stated length and the sound is a fault.
    static let tolerance = 1.0

    /// An MP3 has no index or chapter list checked here, only the length it states, if it does. It
    /// is read through only when the tag that states it does not fit the size of the file; one with
    /// no sound this can read has no findings. Any extension other than `.m4b`, `.m4a` and `.mp3` throws `MP4Error.notMP4`.
    public static func findings(for url: URL) throws -> [Finding] {
        switch url.pathExtension.lowercased() {
        case "m4b", "m4a": return try mp4Findings(url)
        case "mp3": return try mp3Findings(ByteReader(url))
        default: throw MP4Error.notMP4
        }
    }

    private static func mp3Findings(_ f: ByteReader) throws -> [Finding] {
        do {
            guard let length = try MP3Length.wrong(in: f) else { return [] }
            return [length.finding]
        } catch is MP3Error {
            return []
        }
    }

    private static func notHandled(_ detail: String) -> [Finding] {
        [Finding(fault: .notHandled, detail: detail, spans: [])]
    }

    private static func mp4Findings(_ url: URL) throws -> [Finding] {
        let f = try ByteReader(url)
        guard f.count >= 8, try f.u32(at: 4) == 0x66747970 else { throw MP4Error.notMP4 }
        let top = try Boxes.children(of: 0..<f.count, in: f)
        if top.contains(where: { $0.type == "moof" }) {
            return notHandled("It is a fragmented MP4 file.")
        }
        if let moov = top.first(where: { $0.type == "moov" }), try Boxes.child("mvex", of: moov, in: f) != nil {
            return notHandled("It is a fragmented MP4 file.")
        }
        let mp4 = try MP4Audio(url, in: f)
        if let channels = mp4.config?.channels, channels > 2 {
            return notHandled("It has \(channels) channels, and only mono and stereo are handled.")
        }

        var out: [Finding] = []
        if mp4.indexAtEnd {
            out.append(Finding(fault: .indexAtEnd, detail: nil, spans: []))
        }
        let stated = try MovieWriter.statedDurations(of: mp4, in: f)
        let sound = mp4.soundDuration
        if let wrong = stated.first(where: { abs($0 - sound) > tolerance }) {
            out.append(Finding(fault: .wrongLength,
                               detail: "says \(Finding.clock(wrong)), sound is \(Finding.clock(sound))", spans: []))
        }
        out += try FoundLists.read(f, moov: mp4.moov).faults(soundDuration: sound)
        return out
    }
}
