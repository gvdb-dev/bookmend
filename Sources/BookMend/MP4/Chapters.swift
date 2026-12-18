import Foundation

public struct Chapter: Equatable, Sendable {
    /// Seconds from the start of the sound.
    public var start: Double
    public var title: String

    public init(start: Double, title: String) {
        self.start = start
        self.title = title
    }
}

/// The two chapter lists an MP4 can carry, and the rules for when they are broken or disagree:
/// the QuickTime chapter track (the audio track's `tref/chap` points at a text track) and the
/// Nero list (`moov/udta/chpl`).
public enum ChapterList {
    /// Starts further apart than this disagree.
    static let tolerance = 1.0
    private static let day = 86_400.0
    /// The most bytes a title can have in each list.
    static let neroTitleLimit = 255
    static let quickTimeTitleLimit = 0xFFFF - 12

    static func quickTime(_ f: MappedFile, _ audio: MP4Audio) throws -> [Chapter]? {
        guard let track = try ChapterTrack.find(in: f, moov: audio.moov) else { return nil }
        return try track.chapters(in: f)
    }

    static func nero(_ f: MappedFile, _ audio: MP4Audio) throws -> [Chapter]? {
        try NeroList.find(in: f, moov: audio.moov)?.chapters
    }

    /// A start lower than the one before it has wrapped at 24 hours when the sound is longer
    /// than that and the start plus 24 hours falls after the one before and before the end.
    static func wrapped(_ start: Double, after previous: Double, soundDuration: Double) -> Bool {
        start < previous && soundDuration > day && start + day > previous && start + day < soundDuration
    }

    public static func faults(quickTime: [Chapter]?, nero: [Chapter]?, soundDuration: Double) -> [Finding] {
        var out: [Finding] = []
        if let quickTime, let nero, let why = disagreement(quickTime, nero) {
            out.append(Finding(fault: .chaptersDisagree, detail: why, spans: []))
        }
        for (name, list) in [("QuickTime list", quickTime), ("Nero list", nero)] {
            guard let list, let first = problems(list, soundDuration: soundDuration).first else { continue }
            out.append(Finding(fault: .chaptersBroken, detail: "\(name): \(first)", spans: []))
        }
        return out
    }

    /// The list to keep, before cleaning: QuickTime if it is not broken, else Nero if it is not,
    /// else the one with fewer broken chapters (QuickTime on a tie).
    public static func chosen(quickTime: [Chapter]?, nero: [Chapter]?, soundDuration: Double) -> [Chapter] {
        guard let quickTime else { return nero ?? [] }
        guard let nero else { return quickTime }
        let q = problems(quickTime, soundDuration: soundDuration).count
        let n = problems(nero, soundDuration: soundDuration).count
        if q == 0 { return quickTime }
        if n == 0 { return nero }
        return n < q ? nero : quickTime
    }

    /// Wrapped starts get 24 hours added (and so does every chapter after a wrap), starts past
    /// the end are dropped, and a chapter of no length is merged into the next, which keeps
    /// its title.
    public static func cleaned(_ list: [Chapter], soundDuration: Double) -> [Chapter] {
        var unwrapped: [Chapter] = []
        var offset = 0.0
        for c in list {
            if let previous = unwrapped.last?.start,
               wrapped(c.start + offset, after: previous, soundDuration: soundDuration) { offset += day }
            unwrapped.append(Chapter(start: c.start + offset, title: c.title))
        }
        let inside = unwrapped.filter { $0.start < soundDuration }
        var out: [Chapter] = []
        for (i, c) in inside.enumerated() where i + 1 == inside.count || inside[i + 1].start != c.start {
            out.append(c)
        }
        return out
    }

    /// The first problem of each broken chapter, in order, as "chapter 12 starts after the end".
    static func problems(_ list: [Chapter], soundDuration: Double) -> [String] {
        var out: [String] = []
        for (i, c) in list.enumerated() {
            let n = i + 1
            let next = i + 1 < list.count ? list[i + 1].start : soundDuration
            if c.start > soundDuration {
                out.append("chapter \(n) starts after the end")
            } else if i > 0, c.start < list[i - 1].start {
                out.append(wrapped(c.start, after: list[i - 1].start, soundDuration: soundDuration)
                    ? "chapter \(n) has wrapped past 24 hours" : "chapter \(n) starts before chapter \(i)")
            } else if next == c.start {
                out.append("chapter \(n) has no length")
            }
        }
        return out
    }

    /// Why two lists disagree, or nil when they agree.
    static func disagreement(_ quickTime: [Chapter], _ nero: [Chapter]) -> String? {
        if quickTime.count != nero.count {
            return "QuickTime list has \(quickTime.count) chapters, Nero list \(nero.count)"
        }
        for (i, (q, n)) in zip(quickTime, nero).enumerated() where abs(q.start - n.start) > tolerance {
            return "chapter \(i + 1) starts at \(Finding.clock(q.start)) in the QuickTime list, \(Finding.clock(n.start)) in the Nero list"
        }
        return nil
    }

    /// The list with every title cut to at most `limit` bytes of UTF-8, at a character boundary.
    static func cut(_ list: [Chapter], to limit: Int) -> [Chapter] {
        list.map { Chapter(start: $0.start, title: String(decoding: truncated($0.title, to: limit), as: UTF8.self)) }
    }

    /// The UTF-8 of `s`, cut at a character boundary to at most `n` bytes.
    static func truncated(_ s: String, to n: Int) -> Data {
        var out = Data()
        for ch in s {
            let bytes = Array(String(ch).utf8)
            if out.count + bytes.count > n { break }
            out.append(contentsOf: bytes)
        }
        return out
    }

    /// The same titles, and starts within `within` seconds.
    static func same(_ a: [Chapter], _ b: [Chapter], within: Double = 0.001) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { $0.title == $1.title && abs($0.start - $1.start) <= within }
    }
}

/// Both chapter lists of a file as found. A list that cannot be read is marked, not thrown, so
/// the other checks and mends still run.
struct FoundLists {
    var track: ChapterTrack?
    var quickTime: [Chapter]?
    var quickTimeUnreadable = false
    var nero: NeroList?
    var neroUnreadable = false

    var hasQuickTime: Bool { quickTime != nil || quickTimeUnreadable }
    var hasNero: Bool { nero != nil || neroUnreadable }

    static func read(_ f: MappedFile, moov: Box) throws -> FoundLists {
        var out = FoundLists()
        do {
            out.track = try ChapterTrack.find(in: f, moov: moov)
            out.quickTime = try out.track?.chapters(in: f)
        } catch MP4Error.malformed(_) {
            out.track = nil
            out.quickTimeUnreadable = true
        }
        do {
            out.nero = try NeroList.find(in: f, moov: moov)
        } catch MP4Error.malformed(_) {
            out.neroUnreadable = true
        }
        return out
    }

    func faults(soundDuration: Double) -> [Finding] {
        var out = ChapterList.faults(quickTime: quickTime, nero: nero?.chapters, soundDuration: soundDuration)
        if quickTimeUnreadable {
            out.append(Finding(fault: .chaptersBroken, detail: "QuickTime list cannot be read", spans: []))
        }
        if neroUnreadable {
            out.append(Finding(fault: .chaptersBroken, detail: "Nero list cannot be read", spans: []))
        }
        return out
    }
}

/// The QuickTime chapter track: the first text track the audio track's `tref/chap` names.
struct ChapterTrack {
    /// An edit list of the track: the box, whether its entries are 64-bit, and each segment's
    /// duration (movie timescale) and media time.
    struct EditList {
        let box: Box
        let wide: Bool
        let segments: [(duration: UInt64, mediaTime: Int64)]
        /// One segment from media time 0: it can be kept right by setting its duration.
        var isPlain: Bool { segments.count == 1 && segments[0].mediaTime == 0 }
    }

    struct Sample { let offset: Int; let size: Int; let description: Int }

    /// Its place among the `moov`'s tracks.
    let position: Int
    let trak: Box
    let tkhd: Box
    let mdhd: Box
    let stbl: Box
    let timescale: Int
    let samples: [Sample]
    /// Start of each sample in `timescale` ticks.
    let starts: [Int]
    let editList: EditList?

    /// `fileSize` bounds the sample offsets: the size of `f` unless `f` holds only a `moov`.
    static func find(in f: MappedFile, moov: Box, fileSize: Int? = nil) throws -> ChapterTrack? {
        guard let audio = try MP4Audio.audioTrack(of: moov, in: f),
              let tref = try Boxes.child("tref", of: audio.trak, in: f),
              let chap = try Boxes.child("chap", of: tref, in: f) else { return nil }
        var ids: [UInt32] = []
        for i in 0..<(chap.body.count / 4) { ids.append(try f.u32(at: chap.body.lowerBound + 4 * i)) }
        let traks = try Boxes.children(of: moov.body, in: f).filter { $0.type == "trak" }
        for id in ids where id != 0 {
            for (position, trak) in traks.enumerated() where trak.start != audio.trak.start {
                guard let tkhd = try Boxes.child("tkhd", of: trak, in: f), tkhd.body.count >= 24 else { continue }
                let wide = try f.u8(at: tkhd.body.lowerBound) == 1
                guard try f.u32(at: tkhd.body.lowerBound + (wide ? 20 : 12)) == id else { continue }
                guard try isText(trak, in: f) else { break } // a picture track, say: try the next id
                return try read(trak, position: position, tkhd: tkhd, in: f, fileSize: fileSize ?? f.count)
            }
        }
        return nil
    }

    /// Handler "text" or "sbtl", or a first sample entry "text" or "tx3g".
    private static func isText(_ trak: Box, in f: MappedFile) throws -> Bool {
        guard let mdia = try Boxes.child("mdia", of: trak, in: f) else { return false }
        if let hdlr = try Boxes.child("hdlr", of: mdia, in: f), hdlr.body.count >= 12 {
            let handler = try f.u32(at: hdlr.body.lowerBound + 8)
            if handler == 0x7465_7874 || handler == 0x7362_746C { return true } // "text", "sbtl"
        }
        guard let minf = try Boxes.child("minf", of: mdia, in: f),
              let stbl = try Boxes.child("stbl", of: minf, in: f),
              let stsd = try Boxes.child("stsd", of: stbl, in: f), stsd.body.count >= 8,
              let entry = try Boxes.children(of: (stsd.body.lowerBound + 8)..<stsd.body.upperBound, in: f).first
        else { return false }
        return entry.type == "text" || entry.type == "tx3g"
    }

    private static func editList(of trak: Box, in f: MappedFile) throws -> EditList? {
        guard let edts = try Boxes.child("edts", of: trak, in: f),
              let elst = try Boxes.child("elst", of: edts, in: f) else { return nil }
        guard elst.body.count >= 8 else { throw MP4Error.malformed("chapter track elst") }
        let wide = try f.u8(at: elst.body.lowerBound) == 1
        let size = wide ? 20 : 12
        let n = Int(try f.u32(at: elst.body.lowerBound + 4))
        guard n <= (elst.body.count - 8) / size else { throw MP4Error.malformed("chapter track elst") }
        var segments: [(duration: UInt64, mediaTime: Int64)] = []
        for i in 0..<n {
            let p = elst.body.lowerBound + 8 + size * i
            if wide {
                segments.append((try f.u64(at: p), Int64(bitPattern: try f.u64(at: p + 8))))
            } else {
                segments.append((UInt64(try f.u32(at: p)), Int64(Int32(bitPattern: try f.u32(at: p + 4)))))
            }
        }
        return EditList(box: elst, wide: wide, segments: segments)
    }

    private static func read(_ trak: Box, position: Int, tkhd: Box, in f: MappedFile, fileSize: Int) throws -> ChapterTrack {
        let path = "chapter track"
        guard let mdia = try Boxes.child("mdia", of: trak, in: f),
              let mdhd = try Boxes.child("mdhd", of: mdia, in: f), mdhd.body.count >= 20,
              let minf = try Boxes.child("minf", of: mdia, in: f),
              let stbl = try Boxes.child("stbl", of: minf, in: f) else { throw MP4Error.malformed(path) }
        let wide = try f.u8(at: mdhd.body.lowerBound) == 1
        guard !wide || mdhd.body.count >= 32 else { throw MP4Error.malformed(path + " mdhd") }
        let timescale = Int(try f.u32(at: mdhd.body.lowerBound + (wide ? 20 : 12)))
        guard timescale > 0 else { throw MP4Error.malformed(path + " mdhd") }
        let tables = try Boxes.children(of: stbl.body, in: f)
        func table(_ name: String, entry: Int, header: Int = 8) throws -> (box: Box, count: Int)? {
            guard let b = tables.first(where: { $0.type == name }) else { return nil }
            guard b.body.count >= header else { throw MP4Error.malformed(path + " " + name) }
            let n = Int(try f.u32(at: b.body.lowerBound + header - 4))
            guard entry == 0 || n <= (b.body.count - header) / entry else { throw MP4Error.malformed(path + " " + name) }
            return (b, n)
        }

        guard let stsz = try table("stsz", entry: 0, header: 12) else { throw MP4Error.malformed(path + " stsz") }
        let fixed = Int(try f.u32(at: stsz.box.body.lowerBound + 4))
        guard fixed != 0 || stsz.count <= (stsz.box.body.count - 12) / 4, stsz.count <= fileSize else {
            throw MP4Error.malformed(path + " stsz")
        }
        var sizes: [Int] = []
        for i in 0..<stsz.count {
            sizes.append(fixed != 0 ? fixed : Int(try f.u32(at: stsz.box.body.lowerBound + 12 + 4 * i)))
        }

        guard let stts = try table("stts", entry: 8) else { throw MP4Error.malformed(path + " stts") }
        var starts: [Int] = []
        var ticks = 0
        for i in 0..<stts.count {
            let p = stts.box.body.lowerBound + 8 + 8 * i
            let count = Int(try f.u32(at: p)), delta = Int(try f.u32(at: p + 4))
            guard count <= sizes.count - starts.count else { throw MP4Error.malformed(path + " stts") }
            for _ in 0..<count {
                starts.append(ticks)
                let (next, over) = ticks.addingReportingOverflow(delta)
                guard !over else { throw MP4Error.malformed(path + " stts") }
                ticks = next
            }
        }
        guard starts.count == sizes.count else { throw MP4Error.malformed(path + " stts") }

        guard let stsc = try table("stsc", entry: 12) else { throw MP4Error.malformed(path + " stsc") }
        var runs: [(first: Int, perChunk: Int, description: Int)] = []
        for i in 0..<stsc.count {
            let p = stsc.box.body.lowerBound + 8 + 12 * i
            runs.append((Int(try f.u32(at: p)), Int(try f.u32(at: p + 4)), Int(try f.u32(at: p + 8))))
        }

        var chunkStarts: [Int] = []
        if let stco = try table("stco", entry: 4) {
            for i in 0..<stco.count { chunkStarts.append(Int(try f.u32(at: stco.box.body.lowerBound + 8 + 4 * i))) }
        } else if let co64 = try table("co64", entry: 8) {
            for i in 0..<co64.count {
                chunkStarts.append(Int(clamping: try f.u64(at: co64.box.body.lowerBound + 8 + 8 * i)))
            }
        } else {
            throw MP4Error.malformed(path + " stco")
        }

        var samples: [Sample] = []
        var run = 0
        for (c, chunkStart) in chunkStarts.enumerated() {
            while run + 1 < runs.count, runs[run + 1].first <= c + 1 { run += 1 }
            guard !runs.isEmpty, runs[run].first <= c + 1 else { throw MP4Error.malformed(path + " stsc") }
            var at = chunkStart
            for _ in 0..<min(runs[run].perChunk, sizes.count - samples.count) {
                let size = sizes[samples.count]
                guard size <= fileSize, at <= fileSize - size else { throw MP4Error.malformed(path + " stco") }
                samples.append(Sample(offset: at, size: size, description: runs[run].description))
                at += size
            }
        }
        guard samples.count == sizes.count else { throw MP4Error.malformed(path + " stsc") }
        return ChapterTrack(position: position, trak: trak, tkhd: tkhd, mdhd: mdhd, stbl: stbl,
                            timescale: timescale, samples: samples, starts: starts,
                            editList: try editList(of: trak, in: f))
    }

    func titles(in f: MappedFile) throws -> [String] {
        try samples.map { s in
            guard s.size >= 2 else { return "" }
            let length = min(Int(try f.u16(at: s.offset)), s.size - 2)
            return Self.text(try f.bytes((s.offset + 2)..<(s.offset + 2 + length)))
        }
    }

    func chapters(in f: MappedFile) throws -> [Chapter] {
        zip(starts, try titles(in: f)).map { Chapter(start: Double($0) / Double(timescale), title: $1) }
    }

    /// UTF-8, or UTF-16 when the text starts with a byte order mark.
    private static func text(_ d: Data) -> String {
        let b = Array(d)
        if b.count >= 2, b[0] == 0xFE, b[1] == 0xFF { return String(decoding: utf16(b.dropFirst(2), big: true), as: UTF16.self) }
        if b.count >= 2, b[0] == 0xFF, b[1] == 0xFE { return String(decoding: utf16(b.dropFirst(2), big: false), as: UTF16.self) }
        return String(decoding: b, as: UTF8.self)
    }

    private static func utf16(_ b: ArraySlice<UInt8>, big: Bool) -> [UInt16] {
        let a = Array(b)
        return stride(from: 0, to: a.count - 1, by: 2).map { i -> UInt16 in
            let hi = UInt16(a[big ? i : i + 1]), lo = UInt16(a[big ? i + 1 : i])
            return hi << 8 | lo
        }
    }
}

/// The Nero chapter list, `moov/udta/chpl`: a full box, (version 1) four more bytes, a count,
/// then for each chapter a 64-bit start in 100 ns units and a title of up to 255 bytes.
struct NeroList {
    let udta: Box
    let chpl: Box
    /// The bytes from the start of the box's body up to the first chapter, as read.
    let header: Data
    let chapters: [Chapter]

    static func find(in f: MappedFile, moov: Box) throws -> NeroList? {
        guard let udta = try Boxes.child("udta", of: moov, in: f),
              let chpl = try Boxes.child("chpl", of: udta, in: f) else { return nil }
        let body = chpl.body
        guard body.count >= 5 else { throw MP4Error.malformed("chpl") }
        let version = try f.u8(at: body.lowerBound)
        let headerSize = version == 1 ? 9 : 5
        guard body.count >= headerSize else { throw MP4Error.malformed("chpl") }
        // Version 1 has a four-byte reserved field, or (another writer) a one-byte one and a
        // four-byte count; with zero reserved bytes both read as a count in the last four bytes.
        let count = version == 1 ? Int(try f.u32(at: body.lowerBound + 5)) : Int(try f.u8(at: body.lowerBound + 4))
        var chapters: [Chapter] = []
        var p = body.lowerBound + headerSize
        for _ in 0..<min(count, body.count / 9) {
            guard body.upperBound - p >= 9 else { throw MP4Error.malformed("chpl") }
            let start = try f.u64(at: p)
            let length = Int(try f.u8(at: p + 8))
            guard body.upperBound - p - 9 >= length else { throw MP4Error.malformed("chpl") }
            let title = String(decoding: try f.bytes((p + 9)..<(p + 9 + length)), as: UTF8.self)
            chapters.append(Chapter(start: Double(start) / 10_000_000, title: title))
            p += 9 + length
        }
        return NeroList(udta: udta, chpl: chpl, header: try f.bytes(body.lowerBound..<(body.lowerBound + headerSize)),
                        chapters: chapters)
    }

    /// A chapter's start in the Nero list's units (100 ns), or nil when it does not fit.
    static func ticks(_ start: Double) -> UInt64? { UInt64(rounding: max(0, start) * 10_000_000) }

    /// A whole `chpl` box with these chapters, in the header layout read. Nil if the count does
    /// not fit that layout, or a start does not fit its field.
    static func box(_ chapters: [Chapter], header: Data) -> Data? {
        var h = header
        let version = h.first ?? 0
        if version == 1 {
            guard chapters.count <= Int(UInt32.max) else { return nil }
            for (i, b) in MoovEdit.be(UInt32(chapters.count)).enumerated() { h[h.startIndex + 5 + i] = b }
        } else {
            guard chapters.count <= 255 else { return nil }
            h[h.startIndex + 4] = UInt8(chapters.count)
        }
        var body = h
        for c in chapters {
            guard let start = ticks(c.start) else { return nil }
            body.append(contentsOf: MoovEdit.be(start))
            let title = ChapterList.truncated(c.title, to: ChapterList.neroTitleLimit)
            body.append(UInt8(title.count))
            body.append(title)
        }
        return MoovEdit.box("chpl", body)
    }
}
