import BookMend
import Foundation

// MARK: Chapter lists

extension Fixtures {
    /// The timescale of the chapter tracks these fixtures write.
    public static let chapterTimescale = 1000

    private static func box(_ type: String, _ body: Data) -> Data {
        var out = Data(u32(8 + body.count))
        out.append(contentsOf: Array(type.utf8))
        out.append(body)
        return out
    }

    private static func fullBox(_ type: String, flags: Int = 0, _ body: Data) -> Data {
        box(type, Data(u32(flags & 0xFF_FFFF)) + body)
    }

    private static func u32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8((v >> (24 - 8 * $0)) & 0xFF) } }
    private static func u16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }

    /// The file's whole `moov`, and where it was.
    private static func movie(_ url: URL) throws -> Data {
        let d = try Data(contentsOf: url)
        guard let moov = try pieces(d, in: 0..<d.count).first(where: { $0.type == "moov" }) else {
            throw MP4Error.malformed("moov")
        }
        return Data(d[(d.startIndex + moov.start)..<(d.startIndex + moov.start + moov.size)])
    }

    /// Inserts or replaces bytes in `moov`, growing each parent's 32-bit size. Applied last first.
    private static func edit(_ moov: inout Data, _ edits: [(range: Range<Int>, bytes: Data, parents: [Piece])]) {
        for e in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            for p in e.parents { put(&moov, UInt64(be32(moov, p.start) + e.bytes.count - e.range.count), at: p.start, bytes: 4) }
            moov.replaceSubrange(e.range, with: e.bytes)
        }
    }

    /// Adds (or replaces) a Nero chapter list, `moov/udta/chpl` version 1, and writes the index
    /// back the way BookMend does. Starts are written as given, in any order.
    public static func addNeroChapters(_ url: URL, _ chapters: [(Double, String)]) throws {
        var moov = try movie(url)
        let top = Piece(type: "moov", start: 0, size: moov.count)
        var body = Data([1, 0, 0, 0, 0, 0, 0, 0, UInt8(chapters.count)])
        for (start, title) in chapters {
            let t = Array(title.utf8.prefix(255))
            body.append(contentsOf: (0..<8).map { UInt8((Int((start * 10_000_000).rounded()) >> (56 - 8 * $0)) & 0xFF) })
            body.append(UInt8(t.count))
            body.append(contentsOf: t)
        }
        let chpl = box("chpl", body)
        if let udta = try child("udta", of: top, in: moov) {
            if let old = try child("chpl", of: udta, in: moov) {
                edit(&moov, [(old.start..<(old.start + old.size), chpl, [top, udta])])
            } else {
                edit(&moov, [(udta.start + udta.size..<(udta.start + udta.size), chpl, [top, udta])])
            }
        } else {
            edit(&moov, [(moov.count..<moov.count, box("udta", chpl), [top])])
        }
        try FixtureSupport.write(moov: moov, into: url)
    }

    /// Adds a QuickTime chapter track built by hand: a text track (handler "text", a QuickTime
    /// text sample entry, timescale `chapterTimescale`) named by a `tref/chap` in the audio
    /// track, with one sample per chapter (16-bit length, UTF-8, an `encd` box) in an `mdat`
    /// appended at the end of the file. Each sample lasts until the next start, the last until
    /// the end of the sound (at least one tick). Starts must not fall; equal starts make a
    /// chapter of no length, and starts past the end are kept.
    ///
    /// `editList` gives the text track an `edts/elst` of (segment duration in the movie
    /// timescale, media time) entries. `pictureFirst` also adds a picture track (handler "vide",
    /// one 16-byte sample) that the `chap` names before the text track.
    public static func addQuickTimeChapters(_ url: URL, _ chapters: [(Double, String)],
                                            editList: [(Int, Int)]? = nil, pictureFirst: Bool = false) throws {
        let sound = try MP4Audio(url).soundDuration
        let fileSize = try Data(contentsOf: url, options: .alwaysMapped).count
        var moov = try movie(url)
        let top = Piece(type: "moov", start: 0, size: moov.count)
        guard let mvhd = try child("mvhd", of: top, in: moov), moov[mvhd.start + 8] == 0 else {
            throw MP4Error.malformed("fixture mvhd")
        }
        var audioTrak: Piece?
        var highest = 0
        for trak in try pieces(moov, in: 8..<moov.count) where trak.type == "trak" {
            guard let tkhd = try child("tkhd", of: trak, in: moov) else { continue }
            highest = max(highest, be32(moov, tkhd.start + 8 + (moov[tkhd.start + 8] == 1 ? 20 : 12)))
            if let mdia = try child("mdia", of: trak, in: moov), let hdlr = try child("hdlr", of: mdia, in: moov),
               be32(moov, hdlr.start + 16) == 0x736F756E { audioTrak = trak }
        }
        guard let audioTrak, let audioTkhd = try child("tkhd", of: audioTrak, in: moov),
              try child("tref", of: audioTrak, in: moov) == nil else { throw MP4Error.malformed("fixture audio track") }
        let pictureID = highest + 1
        let textID = pictureFirst ? highest + 2 : highest + 1
        let movieScale = be32(moov, mvhd.start + 20)

        let ts = Double(chapterTimescale)
        let ticks = chapters.map { Int(($0.0 * ts).rounded()) }
        let end = Int((sound * ts).rounded())
        var deltas: [Int] = []
        for (i, t) in ticks.enumerated() {
            let d = i + 1 < ticks.count ? ticks[i + 1] - t : max(1, end - t)
            guard d >= 0 else { throw MP4Error.malformed("fixture: starts fall") }
            deltas.append(d)
        }
        var samples = Data()
        var sizes: [Int] = []
        for (_, title) in chapters {
            let text = Array(title.utf8)
            let s = Data(u16(text.count) + text + u32(12) + Array("encd".utf8) + [0, 0, 1, 0])
            sizes.append(s.count)
            samples.append(s)
        }
        let pictureAt = fileSize + 8 + samples.count
        samples.append(Data((0..<16).map { UInt8(0x50 + $0) }))
        let trackTicks = ticks.last.map { $0 + deltas.last! } ?? end
        let trackDuration = Int((Double(trackTicks) / ts * Double(movieScale)).rounded())

        let matrix = [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000].flatMap(u32)
        func tkhd(_ id: Int) -> Data {
            fullBox("tkhd", Data(u32(0) + u32(0) + u32(id) + u32(0) + u32(trackDuration) + u32(0) + u32(0)
                + u16(0) + u16(0) + u16(0) + u16(0) + matrix + u32(0) + u32(0)))
        }
        let mdhd = fullBox("mdhd", Data(u32(0) + u32(0) + u32(chapterTimescale) + u32(trackTicks) + u16(0x15C7) + u16(0)))
        func hdlr(_ type: String) -> Data { fullBox("hdlr", Data(u32(0) + Array(type.utf8) + Array(repeating: 0, count: 13))) }
        let dinf = box("dinf", fullBox("dref", Data(u32(1)) + fullBox("url ", flags: 1, Data())))
        func stbl(entry: Data, deltas: [Int], sizes: [Int], chunk: Int) -> Data {
            var runs: [(Int, Int)] = []
            for d in deltas {
                if let last = runs.last, last.1 == d { runs[runs.count - 1].0 += 1 } else { runs.append((1, d)) }
            }
            return box("stbl", fullBox("stsd", Data(u32(1)) + entry)
                + fullBox("stts", Data(u32(runs.count) + runs.flatMap { u32($0.0) + u32($0.1) }))
                + fullBox("stsc", Data(u32(1) + u32(1) + u32(sizes.count) + u32(1)))
                + fullBox("stsz", Data(u32(0) + u32(sizes.count) + sizes.flatMap(u32)))
                + fullBox("stco", Data(u32(1) + u32(chunk))))
        }
        // A QuickTime text description: display flags, justification, background colour, text
        // box, reserved, font number and face, reserved, foreground colour, an empty font name.
        let textEntry = box("text", Data(
            Array(repeating: 0, count: 6) + u16(1) + u32(0) + u32(0) + Array(repeating: 0, count: 6)
                + Array(repeating: 0, count: 16) + u16(0) + u16(0) + [0] + u16(0)
                + Array(repeating: 0, count: 6) + [0]))
        var text = tkhd(textID)
        if let editList {
            text += box("edts", fullBox("elst", Data(u32(editList.count) + editList.flatMap { u32($0.0) + u32($0.1) + u32(0x0001_0000) })))
        }
        text += box("mdia", mdhd + hdlr("text") + box("minf", fullBox("nmhd", Data()) + dinf
            + stbl(entry: textEntry, deltas: deltas, sizes: sizes, chunk: fileSize + 8)))
        var traks = box("trak", text)
        var ids = [textID]
        if pictureFirst {
            let jpeg = box("jpeg", Data(Array(repeating: 0, count: 6) + u16(1) + Array(repeating: 0, count: 70)))
            let picture = tkhd(pictureID) + box("mdia", mdhd + hdlr("vide") + box("minf",
                fullBox("vmhd", flags: 1, Data(count: 8)) + dinf
                    + stbl(entry: jpeg, deltas: [trackTicks], sizes: [16], chunk: pictureAt)))
            traks = box("trak", picture) + traks
            ids = [pictureID, textID]
        }
        let tref = box("tref", box("chap", Data(ids.flatMap(u32))))

        let nextAt = mvhd.start + 8 + 96
        let tkhdEnd = audioTkhd.start + audioTkhd.size
        edit(&moov, [
            (nextAt..<(nextAt + 4), Data(u32(max(pictureID, textID) + 1)), []),
            (tkhdEnd..<tkhdEnd, tref, [top, audioTrak]),
            (moov.count..<moov.count, traks, [top]),
        ])

        let handle = try FileHandle(forUpdating: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: box("mdat", samples))
        try handle.close()
        try FixtureSupport.write(moov: moov, into: url)
    }
}
