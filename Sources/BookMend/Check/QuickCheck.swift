import Foundation

/// The fast check: reads the structure of a file and decodes nothing.
public enum QuickCheck {
    /// More than this many seconds between a stated length and the sound is a fault.
    static let tolerance = 1.0

    /// An MP3 has no index, stated length or chapter list checked here, so it has no findings.
    /// Any extension other than `.m4b`, `.m4a` and `.mp3` throws `MP4Error.notMP4`.
    public static func findings(for url: URL) throws -> [Finding] {
        switch url.pathExtension.lowercased() {
        case "m4b", "m4a": return try mp4Findings(url)
        case "mp3": return []
        default: throw MP4Error.notMP4
        }
    }

    private static func notHandled(_ detail: String) -> [Finding] {
        [Finding(fault: .notHandled, detail: detail, spans: [])]
    }

    private static func mp4Findings(_ url: URL) throws -> [Finding] {
        let f = try MappedFile(url)
        guard f.count >= 8, try f.u32(at: 4) == 0x66747970 else { throw MP4Error.notMP4 }
        let top = try Boxes.children(of: 0..<f.count, in: f)
        if top.contains(where: { $0.type == "moof" }) {
            return notHandled("It is a fragmented MP4 file.")
        }
        if let moov = top.first(where: { $0.type == "moov" }), try Boxes.child("mvex", of: moov, in: f) != nil {
            return notHandled("It is a fragmented MP4 file.")
        }
        let mp4 = try MP4Audio(url)
        if let channels = mp4.config?.channels, channels > 2 {
            return notHandled("It has \(channels) channels, and only mono and stereo are handled.")
        }

        var out: [Finding] = []
        if mp4.indexAtEnd {
            out.append(Finding(fault: .indexAtEnd, detail: nil, spans: []))
        }
        let stated = try MovieWriter.statedDurations(of: mp4)
        let sound = mp4.soundDuration
        if let wrong = stated.first(where: { abs($0 - sound) > tolerance }) {
            out.append(Finding(fault: .wrongLength,
                               detail: "says \(Finding.clock(wrong)), sound is \(Finding.clock(sound))", spans: []))
        }
        out += ChapterList.faults(quickTime: try ChapterList.quickTime(f, mp4), nero: try ChapterList.nero(f, mp4),
                                  soundDuration: sound)
        return out
    }
}
