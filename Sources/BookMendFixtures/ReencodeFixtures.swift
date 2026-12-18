import BookMend
import Foundation

// MARK: Mixed formats

extension Fixtures {
    /// The sample tables of a file as `makeAAC` writes it.
    private struct Tables {
        var entry: Data
        var timescale: Int
        var stts: [(count: Int, delta: Int)]
        var sizes: [Int]
        var stsc: [(first: Int, perChunk: Int)]
        var chunkOffsets: [Int]
        var mdatBody: Range<Int>
    }

    private static func word(_ v: Int) -> [UInt8] { (0..<4).map { UInt8((v >> (24 - 8 * $0)) & 0xFF) } }

    private static func tables(_ d: Data) throws -> Tables {
        let top = try pieces(d, in: 0..<d.count)
        guard let moov = top.first(where: { $0.type == "moov" }), let mdat = top.first(where: { $0.type == "mdat" }),
              let trak = try child("trak", of: moov, in: d), let mdia = try child("mdia", of: trak, in: d),
              let mdhd = try child("mdhd", of: mdia, in: d), d[mdhd.start + 8] == 0,
              let minf = try child("minf", of: mdia, in: d), let stbl = try child("stbl", of: minf, in: d),
              let stsd = try child("stsd", of: stbl, in: d), let stts = try child("stts", of: stbl, in: d),
              let stsz = try child("stsz", of: stbl, in: d), let stsc = try child("stsc", of: stbl, in: d),
              let stco = try child("stco", of: stbl, in: d)
        else { throw MP4Error.malformed("fixture: not a plain AAC file") }
        guard be32(d, stsd.start + 12) == 1 else { throw MP4Error.malformed("fixture: stsd") }
        let entry = Data(d[(stsd.start + 16)..<(stsd.start + 16 + be32(d, stsd.start + 16))])
        let runs = (0..<be32(d, stts.start + 12)).map { (count: be32(d, stts.start + 16 + 8 * $0), delta: be32(d, stts.start + 20 + 8 * $0)) }
        let fixed = be32(d, stsz.start + 12), n = be32(d, stsz.start + 16)
        let sizes = (0..<n).map { fixed != 0 ? fixed : be32(d, stsz.start + 20 + 4 * $0) }
        let map = (0..<be32(d, stsc.start + 12)).map {
            (first: be32(d, stsc.start + 16 + 12 * $0), perChunk: be32(d, stsc.start + 20 + 12 * $0))
        }
        let offsets = (0..<be32(d, stco.start + 12)).map { be32(d, stco.start + 16 + 4 * $0) }
        return Tables(entry: entry, timescale: be32(d, mdhd.start + 20), stts: runs, sizes: sizes, stsc: map,
                      chunkOffsets: offsets, mdatBody: (mdat.start + 8)..<(mdat.start + mdat.size))
    }

    /// Joins two files as `makeAAC` writes them into one book with two sample descriptions:
    /// the packets of `first` (description 1), then those of `second` (description 2), in one
    /// `mdat`. The second file's times are put into the first's timescale, so its rate should
    /// divide the first's (22.05 kHz after 44.1 kHz, say). The index is the first file's, with
    /// new sample tables and durations; the result is `ftyp`, `moov`, `mdat`.
    public static func joinParts(_ first: URL, _ second: URL, to url: URL) throws {
        let a = try Data(contentsOf: first), b = try Data(contentsOf: second)
        let ta = try tables(a), tb = try tables(b)
        guard ta.timescale % tb.timescale == 0 else { throw MP4Error.malformed("fixture: timescales") }
        let scale = ta.timescale / tb.timescale

        let top = try pieces(a, in: 0..<a.count)
        guard let ftyp = top.first(where: { $0.type == "ftyp" }), let moovPiece = top.first(where: { $0.type == "moov" })
        else { throw MP4Error.malformed("fixture: ftyp") }
        var moov = Data(a[moovPiece.start..<(moovPiece.start + moovPiece.size)])
        // The first file's udta holds its own gapless info (priming and length): leave it out.
        if let udta = try child("udta", of: Piece(type: "moov", start: 0, size: moov.count), in: moov) {
            put(&moov, UInt64(moov.count - udta.size), at: 0, bytes: 4)
            moov.removeSubrange(udta.start..<(udta.start + udta.size))
        }
        let m = Piece(type: "moov", start: 0, size: moov.count)
        guard let mvhd = try child("mvhd", of: m, in: moov), moov[mvhd.start + 8] == 0,
              let trak = try child("trak", of: m, in: moov), let tkhd = try child("tkhd", of: trak, in: moov),
              moov[tkhd.start + 8] == 0, let mdia = try child("mdia", of: trak, in: moov),
              let mdhd = try child("mdhd", of: mdia, in: moov), let minf = try child("minf", of: mdia, in: moov),
              let stbl = try child("stbl", of: minf, in: moov)
        else { throw MP4Error.malformed("fixture: moov") }

        func u32s(_ values: [Int]) -> Data { Data(values.flatMap(word)) }
        func full(_ type: String, _ body: Data) -> Data {
            var out = Data(word(16 + body.count - 4) + Array(type.utf8) + [0, 0, 0, 0])
            out.append(body)
            return out
        }
        let runs = ta.stts + tb.stts.map { (count: $0.count, delta: $0.delta * scale) }
        let chunksA = ta.chunkOffsets.count
        let stsc = ta.stsc.map { [$0.first, $0.perChunk, 1] } + tb.stsc.map { [$0.first + chunksA, $0.perChunk, 2] }
        let sizes = ta.sizes + tb.sizes
        let stcoCount = chunksA + tb.chunkOffsets.count
        let stsd = full("stsd", u32s([2]) + ta.entry + tb.entry)
        func newStbl(_ offsets: [Int]) -> Data {
            let body = stsd
                + full("stts", u32s([runs.count] + runs.flatMap { [$0.count, $0.delta] }))
                + full("stsc", u32s([stsc.count] + stsc.flatMap { $0 }))
                + full("stsz", u32s([0, sizes.count] + sizes))
                + full("stco", u32s([offsets.count] + offsets))
            return Data(word(8 + body.count) + Array("stbl".utf8)) + body
        }
        let placeholder = newStbl(Array(repeating: 0, count: stcoCount))
        let delta = placeholder.count - stbl.size
        for p in [m, trak, mdia, minf] { put(&moov, UInt64(be32(moov, p.start) + delta), at: p.start, bytes: 4) }

        // Durations, in the media and the movie timescale.
        let ticks = runs.reduce(0) { $0 + $1.count * $1.delta }
        let movieScale = be32(moov, mvhd.start + 20)
        let movieTicks = Int((Double(ticks) / Double(ta.timescale) * Double(movieScale)).rounded())
        put(&moov, UInt64(movieTicks), at: mvhd.start + 24, bytes: 4)
        put(&moov, UInt64(movieTicks), at: tkhd.start + 28, bytes: 4)
        put(&moov, UInt64(ticks), at: mdhd.start + 24, bytes: 4)

        let bodyStart = ftyp.size + moov.count + delta + 8
        let offsets = ta.chunkOffsets.map { bodyStart + $0 - ta.mdatBody.lowerBound }
            + tb.chunkOffsets.map { bodyStart + ta.mdatBody.count + $0 - tb.mdatBody.lowerBound }
        moov.replaceSubrange(stbl.start..<(stbl.start + stbl.size), with: newStbl(offsets))

        var out = Data(a[ftyp.start..<(ftyp.start + ftyp.size)])
        out.append(moov)
        out.append(contentsOf: word(8 + ta.mdatBody.count + tb.mdatBody.count) + Array("mdat".utf8))
        out.append(a[ta.mdatBody])
        out.append(b[tb.mdatBody])
        try out.write(to: url)
    }
}

// MARK: Long files

extension Fixtures {
    /// Writes a long file quickly: the packets of `seed` (a file as `makeAAC` writes it), `times`
    /// over, one after another in one `mdat`, with the seed's sample description and new sample
    /// tables and durations. The seed's gapless info is left out. The result is `ftyp`, `moov`,
    /// `mdat`, so the index is at the front.
    public static func repeatSound(_ seed: URL, times: Int, to url: URL) throws {
        precondition(times >= 1)
        let a = try Data(contentsOf: seed)
        let ta = try tables(a)
        let top = try pieces(a, in: 0..<a.count)
        guard let ftyp = top.first(where: { $0.type == "ftyp" }), let moovPiece = top.first(where: { $0.type == "moov" })
        else { throw MP4Error.malformed("fixture: ftyp") }
        var moov = Data(a[moovPiece.start..<(moovPiece.start + moovPiece.size)])
        if let udta = try child("udta", of: Piece(type: "moov", start: 0, size: moov.count), in: moov) {
            put(&moov, UInt64(moov.count - udta.size), at: 0, bytes: 4)
            moov.removeSubrange(udta.start..<(udta.start + udta.size))
        }
        let m = Piece(type: "moov", start: 0, size: moov.count)
        guard let mvhd = try child("mvhd", of: m, in: moov), moov[mvhd.start + 8] == 0,
              let trak = try child("trak", of: m, in: moov), let tkhd = try child("tkhd", of: trak, in: moov),
              moov[tkhd.start + 8] == 0, let mdia = try child("mdia", of: trak, in: moov),
              let mdhd = try child("mdhd", of: mdia, in: moov), let minf = try child("minf", of: mdia, in: moov),
              let stbl = try child("stbl", of: minf, in: moov)
        else { throw MP4Error.malformed("fixture: moov") }

        func u32s(_ values: [Int]) -> Data { Data(values.flatMap(word)) }
        func full(_ type: String, _ body: Data) -> Data {
            var out = Data(word(16 + body.count - 4) + Array(type.utf8) + [0, 0, 0, 0])
            out.append(body)
            return out
        }
        let runs = Array([[(count: Int, delta: Int)]](repeating: ta.stts, count: times).joined())
        let chunks = ta.chunkOffsets.count
        let stsc = (0..<times).flatMap { k in ta.stsc.map { [$0.first + k * chunks, $0.perChunk, 1] } }
        let sizes = Array([[Int]](repeating: ta.sizes, count: times).joined())
        let stsd = full("stsd", u32s([1]) + ta.entry)
        func newStbl(_ offsets: [Int]) -> Data {
            let body = stsd
                + full("stts", u32s([runs.count] + runs.flatMap { [$0.count, $0.delta] }))
                + full("stsc", u32s([stsc.count] + stsc.flatMap { $0 }))
                + full("stsz", u32s([0, sizes.count] + sizes))
                + full("stco", u32s([offsets.count] + offsets))
            return Data(word(8 + body.count) + Array("stbl".utf8)) + body
        }
        let placeholder = newStbl(Array(repeating: 0, count: chunks * times))
        let delta = placeholder.count - stbl.size
        for p in [m, trak, mdia, minf] { put(&moov, UInt64(be32(moov, p.start) + delta), at: p.start, bytes: 4) }

        let ticks = runs.reduce(0) { $0 + $1.count * $1.delta }
        let movieScale = be32(moov, mvhd.start + 20)
        let movieTicks = Int((Double(ticks) / Double(ta.timescale) * Double(movieScale)).rounded())
        put(&moov, UInt64(movieTicks), at: mvhd.start + 24, bytes: 4)
        put(&moov, UInt64(movieTicks), at: tkhd.start + 28, bytes: 4)
        put(&moov, UInt64(ticks), at: mdhd.start + 24, bytes: 4)

        let bodyStart = ftyp.size + moov.count + delta + 8
        let body = a[ta.mdatBody]
        let offsets = (0..<times).flatMap { k in
            ta.chunkOffsets.map { bodyStart + k * body.count + $0 - ta.mdatBody.lowerBound }
        }
        moov.replaceSubrange(stbl.start..<(stbl.start + stbl.size), with: newStbl(offsets))

        var out = Data(a[ftyp.start..<(ftyp.start + ftyp.size)])
        out.append(moov)
        out.append(contentsOf: word(8 + body.count * times) + Array("mdat".utf8))
        for _ in 0..<times { out.append(body) }
        try out.write(to: url)
    }
}

// MARK: Tags

extension Fixtures {
    /// Adds a title (`©nam`) and a cover (`covr`, JPEG) to `moov/udta/meta/ilst`, as
    /// `makeAAC` writes it (its `ilst` holds the gapless info), and writes the index back the
    /// way BookMend does.
    public static func addTags(_ url: URL, title: String, cover: Data) throws {
        let d = try Data(contentsOf: url)
        guard let moovPiece = try pieces(d, in: 0..<d.count).first(where: { $0.type == "moov" }) else {
            throw MP4Error.malformed("moov")
        }
        var moov = Data(d[moovPiece.start..<(moovPiece.start + moovPiece.size)])
        let m = Piece(type: "moov", start: 0, size: moov.count)
        guard let udta = try child("udta", of: m, in: moov), let meta = try child("meta", of: udta, in: moov),
              let ilst = try pieces(moov, in: (meta.start + 12)..<(meta.start + meta.size)).first(where: { $0.type == "ilst" })
        else { throw MP4Error.malformed("fixture: no udta/meta/ilst") }
        func item(_ type: [UInt8], _ dataType: Int, _ value: Data) -> Data {
            let data = Data(word(16 + value.count) + Array("data".utf8) + word(dataType) + word(0)) + value
            return Data(word(8 + data.count) + type) + data
        }
        let items = item([0xA9] + Array("nam".utf8), 1, Data(title.utf8)) + item(Array("covr".utf8), 13, cover)
        for p in [m, udta, meta, ilst] { put(&moov, UInt64(be32(moov, p.start) + items.count), at: p.start, bytes: 4) }
        moov.insert(contentsOf: items, at: ilst.start + ilst.size)
        try FixtureSupport.write(moov: moov, into: url)
    }
}
