import Foundation
@testable import BookMend

// MARK: Chapter lists

extension Fixtures {
    /// The timescale of the chapter tracks these fixtures write.
    public static let chapterTimescale = 1000

    /// Adds (or replaces) a Nero chapter list, `moov/udta/chpl` version 1, with BookMend's own
    /// `MovieWriter`. Starts are written as given, in any order.
    public static func addNeroChapters(_ url: URL, _ chapters: [(Double, String)]) throws {
        let audio = try MP4Audio(url)
        var moov = try MappedFile(url).bytes(audio.moov.start..<(audio.moov.start + audio.moov.size))
        let f = MappedFile(data: moov)
        guard let top = try Boxes.children(of: 0..<f.count, in: f).first,
              let chpl = NeroList.box(chapters.map { Chapter(start: $0.0, title: $0.1) },
                                      header: Data([1, 0, 0, 0, 0, 0, 0, 0, 0])) else { throw MP4Error.malformed("chpl") }
        let change: MoovEdit.Change
        if let udta = try Boxes.child("udta", of: top, in: f) {
            if let old = try Boxes.child("chpl", of: udta, in: f) {
                change = MoovEdit.Change(range: old.start..<(old.start + old.size), bytes: chpl, parents: [top, udta])
            } else {
                let end = udta.start + udta.size
                change = MoovEdit.Change(range: end..<end, bytes: chpl, parents: [top, udta])
            }
        } else {
            let end = top.start + top.size
            change = MoovEdit.Change(range: end..<end, bytes: MoovEdit.box("udta", chpl), parents: [top])
        }
        try MoovEdit.apply([change], to: &moov)
        try MovieWriter.write(moov: moov, into: url, placement: .whereItIs)
    }

    /// Adds a QuickTime chapter track built by hand: a text track (handler "text", a QuickTime
    /// text sample entry, timescale `chapterTimescale`) named by a `tref/chap` in the audio
    /// track, with one sample per chapter (16-bit length, UTF-8, an `encd` box) in an `mdat`
    /// appended at the end of the file. Each sample lasts until the next start, the last until
    /// the end of the sound (at least one tick). Starts must not fall; equal starts make a
    /// chapter of no length, and starts past the end are kept.
    public static func addQuickTimeChapters(_ url: URL, _ chapters: [(Double, String)]) throws {
        let audio = try MP4Audio(url)
        let fileSize = try MappedFile(url).count
        var moov = try MappedFile(url).bytes(audio.moov.start..<(audio.moov.start + audio.moov.size))
        let f = MappedFile(data: moov)
        guard let top = try Boxes.children(of: 0..<f.count, in: f).first,
              let mvhd = try Boxes.child("mvhd", of: top, in: f), try f.u8(at: mvhd.body.lowerBound) == 0,
              let (audioTrak, _) = try MP4Audio.audioTrack(of: top, in: f),
              let audioTkhd = try Boxes.child("tkhd", of: audioTrak, in: f),
              try Boxes.child("tref", of: audioTrak, in: f) == nil else { throw MP4Error.malformed("fixture moov") }

        var highest: UInt32 = 0
        for trak in try Boxes.children(of: top.body, in: f) where trak.type == "trak" {
            guard let tkhd = try Boxes.child("tkhd", of: trak, in: f) else { continue }
            let wide = try f.u8(at: tkhd.body.lowerBound) == 1
            highest = max(highest, try f.u32(at: tkhd.body.lowerBound + (wide ? 20 : 12)))
        }
        let id = highest + 1
        let movieScale = Int(try f.u32(at: mvhd.body.lowerBound + 12))

        // Samples, in the order given, in one chunk.
        let ts = Double(chapterTimescale)
        let ticks = chapters.map { Int(($0.0 * ts).rounded()) }
        let end = Int((audio.soundDuration * ts).rounded())
        var deltas: [Int] = []
        for (i, t) in ticks.enumerated() {
            let d = i + 1 < ticks.count ? ticks[i + 1] - t : max(1, end - t)
            guard d >= 0 else { throw MP4Error.malformed("fixture: starts fall") }
            deltas.append(d)
        }
        var samples = Data()
        var sizes: [Int] = []
        for (_, title) in chapters {
            let text = Data(title.utf8)
            var s = Data(MoovEdit.be(UInt16(text.count)))
            s.append(text)
            s.append(contentsOf: [0, 0, 0, 12] + Array("encd".utf8) + [0, 0, 1, 0])
            sizes.append(s.count)
            samples.append(s)
        }
        let trackTicks = ticks.last.map { $0 + deltas.last! } ?? end

        func u32(_ v: Int) -> [UInt8] { MoovEdit.be(UInt32(v)) }
        func u16(_ v: Int) -> [UInt8] { MoovEdit.be(UInt16(v)) }
        let matrix = [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000].flatMap(u32)
        let tkhd = MoovEdit.fullBox("tkhd", Data(
            u32(0) + u32(0) + u32(Int(id)) + u32(0) + u32(Int((Double(trackTicks) / ts * Double(movieScale)).rounded()))
                + u32(0) + u32(0) + u16(0) + u16(0) + u16(0) + u16(0) + matrix + u32(0) + u32(0)))
        let mdhd = MoovEdit.fullBox("mdhd", Data(u32(0) + u32(0) + u32(chapterTimescale) + u32(trackTicks) + u16(0x15C7) + u16(0)))
        let hdlr = MoovEdit.fullBox("hdlr", Data(u32(0) + Array("text".utf8) + Array(repeating: 0, count: 13)))
        // A QuickTime text description: display flags, justification, background colour, text
        // box, reserved, font number and face, reserved, foreground colour, an empty font name.
        let textEntry = MoovEdit.box("text", Data(
            Array(repeating: 0, count: 6) + u16(1) + u32(0) + u32(0) + Array(repeating: 0, count: 6)
                + Array(repeating: 0, count: 8) + Array(repeating: 0, count: 8) + u16(0) + u16(0) + [0] + u16(0)
                + Array(repeating: 0, count: 6) + [0]))
        let stsd = MoovEdit.fullBox("stsd", Data(u32(1)) + textEntry)
        var runs: [(Int, Int)] = []
        for d in deltas {
            if let last = runs.last, last.1 == d { runs[runs.count - 1].0 += 1 } else { runs.append((1, d)) }
        }
        let stts = MoovEdit.fullBox("stts", Data(u32(runs.count) + runs.flatMap { u32($0.0) + u32($0.1) }))
        let stsc = MoovEdit.fullBox("stsc", Data(u32(1) + u32(1) + u32(chapters.count) + u32(1)))
        let stsz = MoovEdit.fullBox("stsz", Data(u32(0) + u32(sizes.count) + sizes.flatMap(u32)))
        let stco = MoovEdit.fullBox("stco", Data(u32(1) + u32(fileSize + 8)))
        let stbl = MoovEdit.box("stbl", stsd + stts + stsc + stsz + stco)
        let dinf = MoovEdit.box("dinf", MoovEdit.fullBox("dref", Data(u32(1)) + MoovEdit.fullBox("url ", flags: 1, Data())))
        let minf = MoovEdit.box("minf", MoovEdit.fullBox("nmhd", Data()) + dinf + stbl)
        let trak = MoovEdit.box("trak", tkhd + MoovEdit.box("mdia", mdhd + hdlr + minf))
        let tref = MoovEdit.box("tref", MoovEdit.box("chap", Data(u32(Int(id)))))

        let nextAt = mvhd.body.lowerBound + 96
        let tkhdEnd = audioTkhd.start + audioTkhd.size
        let moovEnd = top.start + top.size
        try MoovEdit.apply([
            MoovEdit.Change(range: nextAt..<(nextAt + 4), bytes: Data(u32(Int(id) + 1)), parents: []),
            MoovEdit.Change(range: tkhdEnd..<tkhdEnd, bytes: tref, parents: [top, audioTrak]),
            MoovEdit.Change(range: moovEnd..<moovEnd, bytes: trak, parents: [top]),
        ], to: &moov)

        let handle = try FileHandle(forUpdating: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: MoovEdit.box("mdat", samples))
        try handle.close()
        try MovieWriter.write(moov: moov, into: url, placement: .whereItIs)
    }
}
