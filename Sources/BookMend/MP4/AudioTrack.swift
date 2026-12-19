import Foundation

public struct AACConfig: Equatable, Sendable {
    public let objectType: Int
    public let sampleRate: Int
    public let channels: Int
    public let cookie: Data
}

public struct PacketTable {
    public let offsets: [Int]
    public let sizes: [Int]
    /// Seconds, start of each packet.
    public let times: [Double]
    public let packetDuration: Double
    /// The sample description of each packet, as in `stsc` (1-based; values above 65535 are
    /// held as 65535). Compact, since a book has over a million packets.
    public let descriptionIndices: [UInt16]
}

public struct MP4Audio {
    let topLevel: [Box]
    let moov: Box
    /// The file this was read from.
    let source: URL
    public let packets: PacketTable
    public let config: AACConfig?
    public let sampleEntryCount: Int
    /// The stsd entry type, for example "mp4a".
    public let codec: String
    /// From mvhd, seconds.
    public let movieDuration: Double
    /// From mdhd, seconds.
    public let trackDuration: Double
    /// Sum of stts, seconds.
    public let soundDuration: Double

    /// True when the index (moov) comes after the sound (mdat).
    public var indexAtEnd: Bool {
        guard let mdat = topLevel.first(where: { $0.type == "mdat" }) else { return false }
        return moov.start > mdat.start
    }

    public init(_ url: URL) throws { try self.init(url, in: ByteReader(url)) }

    /// As `init(_:)`, with the file already open.
    init(_ url: URL, in f: ByteReader) throws {
        guard f.count >= 8 else { throw MP4Error.notMP4 }
        guard try f.u32(at: 4) == 0x66747970 else { throw MP4Error.notMP4 } // "ftyp"
        let top = try Boxes.children(of: 0..<f.count, in: f)
        if top.contains(where: { $0.type == "moof" }) { throw MP4Error.fragmented }
        guard let moov = top.first(where: { $0.type == "moov" }) else { throw MP4Error.malformed("moov") }
        if try Boxes.child("mvex", of: moov, in: f) != nil { throw MP4Error.fragmented }
        self.topLevel = top
        self.moov = moov
        self.source = url

        // mvhd
        guard let mvhd = try Boxes.child("mvhd", of: moov, in: f) else { throw MP4Error.malformed("moov/mvhd") }
        let (mvTS, mvDur) = try Self.timescaleAndDuration(mvhd, in: f, path: "moov/mvhd")
        movieDuration = Double(mvDur) / Double(mvTS)

        // The audio track.
        guard let audio = try Self.audioTrack(of: moov, in: f) else { throw MP4Error.noAudioTrack }
        let base = "moov/trak/mdia"
        guard let mdhd = try Boxes.child("mdhd", of: audio.mdia, in: f) else { throw MP4Error.malformed(base + "/mdhd") }
        let (ts, dur) = try Self.timescaleAndDuration(mdhd, in: f, path: base + "/mdhd")
        trackDuration = Double(dur) / Double(ts)

        guard let minf = try Boxes.child("minf", of: audio.mdia, in: f),
              let stbl = try Boxes.child("stbl", of: minf, in: f) else { throw MP4Error.malformed(base + "/minf/stbl") }
        let sp = base + "/minf/stbl/"
        func need(_ name: String) throws -> Box {
            guard let b = try Boxes.child(name, of: stbl, in: f) else { throw MP4Error.malformed(sp + name) }
            return b
        }

        // stsd
        let stsd = try need("stsd")
        guard stsd.body.count >= 8 else { throw MP4Error.malformed(sp + "stsd") }
        sampleEntryCount = Int(try f.u32(at: stsd.body.lowerBound + 4))
        let entries = try Boxes.children(of: (stsd.body.lowerBound + 8)..<stsd.body.upperBound, in: f)
        guard let entry = entries.first else { throw MP4Error.malformed(sp + "stsd") }
        codec = entry.type
        config = try Self.readConfig(entry: entry, in: f)

        // stts
        let stts = try need("stts")
        guard stts.body.count >= 8 else { throw MP4Error.malformed(sp + "stts") }
        let sttsCount = Int(try f.u32(at: stts.body.lowerBound + 4))
        guard sttsCount <= (stts.body.count - 8) / 8 else { throw MP4Error.malformed(sp + "stts") }
        var runs: [(count: Int, delta: Int)] = []
        var totalSamples = 0
        var totalTicks = 0
        for i in 0..<sttsCount {
            let p = stts.body.lowerBound + 8 + i * 8
            let c = Int(try f.u32(at: p)), d = Int(try f.u32(at: p + 4))
            runs.append((c, d))
            totalSamples += c
            let (prod, o1) = c.multipliedReportingOverflow(by: d)
            let (sum, o2) = totalTicks.addingReportingOverflow(prod)
            guard !o1, !o2 else { throw MP4Error.malformed(sp + "stts") }
            totalTicks = sum
        }
        soundDuration = Double(totalTicks) / Double(ts)

        // stsz
        let stsz = try need("stsz")
        guard stsz.body.count >= 12 else { throw MP4Error.malformed(sp + "stsz") }
        let fixed = Int(try f.u32(at: stsz.body.lowerBound + 4))
        let n = Int(try f.u32(at: stsz.body.lowerBound + 8))
        var sizes: [Int] = []
        if fixed == 0 {
            guard n <= (stsz.body.count - 12) / 4 else { throw MP4Error.malformed(sp + "stsz") }
            sizes.reserveCapacity(n)
            try f.forEachU32(at: stsz.body.lowerBound + 12, count: n) { sizes.append(Int($0)) }
        } else {
            guard n <= f.count / fixed else { throw MP4Error.malformed(sp + "stsz") }
            sizes = Array(repeating: fixed, count: n)
        }
        guard totalSamples == n else { throw MP4Error.malformed(sp + "stts") }

        // stsc
        let stsc = try need("stsc")
        guard stsc.body.count >= 8 else { throw MP4Error.malformed(sp + "stsc") }
        let scCount = Int(try f.u32(at: stsc.body.lowerBound + 4))
        guard scCount <= (stsc.body.count - 8) / 12 else { throw MP4Error.malformed(sp + "stsc") }
        var map: [(first: Int, perChunk: Int, description: UInt16)] = []
        for i in 0..<scCount {
            let p = stsc.body.lowerBound + 8 + i * 12
            map.append((Int(try f.u32(at: p)), Int(try f.u32(at: p + 4)), UInt16(min(try f.u32(at: p + 8), 65535))))
        }

        // stco / co64
        var chunkOffsets: [Int] = []
        if let stco = try Boxes.child("stco", of: stbl, in: f) {
            guard stco.body.count >= 8 else { throw MP4Error.malformed(sp + "stco") }
            let c = Int(try f.u32(at: stco.body.lowerBound + 4))
            guard c <= (stco.body.count - 8) / 4 else { throw MP4Error.malformed(sp + "stco") }
            chunkOffsets.reserveCapacity(c)
            try f.forEachU32(at: stco.body.lowerBound + 8, count: c) { chunkOffsets.append(Int($0)) }
        } else if let co64 = try Boxes.child("co64", of: stbl, in: f) {
            guard co64.body.count >= 8 else { throw MP4Error.malformed(sp + "co64") }
            let c = Int(try f.u32(at: co64.body.lowerBound + 4))
            guard c <= (co64.body.count - 8) / 8 else { throw MP4Error.malformed(sp + "co64") }
            chunkOffsets.reserveCapacity(c)
            for i in 0..<c {
                let v = try f.u64(at: co64.body.lowerBound + 8 + i * 8)
                guard v <= UInt64(Int.max) else { throw MP4Error.malformed(sp + "co64") }
                chunkOffsets.append(Int(v))
            }
        } else {
            throw MP4Error.malformed(sp + "stco")
        }

        // Offsets: walk chunks, using the stsc run in force for each.
        var offsets: [Int] = []
        offsets.reserveCapacity(n)
        var descriptionIndices: [UInt16] = []
        descriptionIndices.reserveCapacity(n)
        var sample = 0
        var run = 0
        for (ci, chunkStart) in chunkOffsets.enumerated() {
            guard chunkStart <= f.count else { throw MP4Error.malformed(sp + "stco") }
            let chunkNumber = ci + 1
            while run + 1 < map.count, map[run + 1].first <= chunkNumber { run += 1 }
            guard !map.isEmpty, map[run].first <= chunkNumber else { throw MP4Error.malformed(sp + "stsc") }
            var off = chunkStart
            for _ in 0..<map[run].perChunk {
                guard sample < n else { throw MP4Error.malformed(sp + "stsc") }
                offsets.append(off)
                descriptionIndices.append(map[run].description)
                let (next, o) = off.addingReportingOverflow(sizes[sample])
                guard !o else { throw MP4Error.malformed(sp + "stco") }
                off = next
                sample += 1
            }
        }
        guard sample == n else { throw MP4Error.malformed(sp + "stsc") }
        for i in 0..<n where sizes[i] > f.count || offsets[i] > f.count - sizes[i] {
            throw MP4Error.malformed(sp + "stco")
        }

        // Times.
        var times: [Double] = []
        times.reserveCapacity(n)
        var ticks = 0
        for r in runs {
            for _ in 0..<r.count {
                times.append(Double(ticks) / Double(ts))
                ticks += r.delta
            }
        }
        packets = PacketTable(offsets: offsets, sizes: sizes, times: times,
                              packetDuration: Double(runs.first?.delta ?? 0) / Double(ts),
                              descriptionIndices: descriptionIndices)
    }

    /// The first track whose handler is "soun".
    static func audioTrack(of moov: Box, in f: ByteReader) throws -> (trak: Box, mdia: Box)? {
        for trak in try Boxes.children(of: moov.body, in: f) where trak.type == "trak" {
            guard let mdia = try Boxes.child("mdia", of: trak, in: f),
                  let hdlr = try Boxes.child("hdlr", of: mdia, in: f),
                  hdlr.body.count >= 12 else { continue }
            if try f.u32(at: hdlr.body.lowerBound + 8) == 0x736F756E { // "soun"
                return (trak, mdia)
            }
        }
        return nil
    }

    private static func timescaleAndDuration(_ b: Box, in f: ByteReader, path: String) throws -> (Int, UInt64) {
        let p = b.body.lowerBound
        guard b.body.count >= 4 else { throw MP4Error.malformed(path) }
        let version = try f.u8(at: p)
        let ts: UInt32, dur: UInt64
        if version == 1 {
            guard b.body.count >= 32 else { throw MP4Error.malformed(path) }
            ts = try f.u32(at: p + 20)
            dur = try f.u64(at: p + 24)
        } else {
            guard b.body.count >= 20 else { throw MP4Error.malformed(path) }
            ts = try f.u32(at: p + 12)
            dur = UInt64(try f.u32(at: p + 16))
        }
        guard ts > 0 else { throw MP4Error.malformed(path) }
        return (Int(ts), dur)
    }

    /// Reads the AAC configuration from an audio sample entry's esds, if there is one.
    private static func readConfig(entry: Box, in f: ByteReader) throws -> AACConfig? {
        guard entry.body.count >= 28 else { return nil }
        let version = try f.u16(at: entry.body.lowerBound + 8)
        let skip = version == 1 ? 44 : version == 2 ? 64 : 28
        guard entry.body.count >= skip else { return nil }
        let inner = try Boxes.children(of: (entry.body.lowerBound + skip)..<entry.body.upperBound, in: f)
        guard let esds = inner.first(where: { $0.type == "esds" }), esds.body.count > 4 else { return nil }
        var pos = esds.body.lowerBound + 4
        let end = esds.body.upperBound

        func descriptor(_ pos: inout Int, end: Int) throws -> (tag: Int, body: Range<Int>)? {
            guard pos < end else { return nil }
            let tag = Int(try f.u8(at: pos))
            pos += 1
            var len = 0
            for _ in 0..<4 {
                guard pos < end else { throw MP4Error.malformed("esds") }
                let b = Int(try f.u8(at: pos))
                pos += 1
                len = len << 7 | (b & 0x7f)
                if b & 0x80 == 0 { break }
            }
            guard len <= end - pos else { throw MP4Error.malformed("esds") }
            return (tag, pos..<(pos + len))
        }

        var cur = pos
        guard let es = try descriptor(&cur, end: end), es.tag == 3 else { return nil }
        pos = es.body.lowerBound
        guard es.body.count >= 3 else { throw MP4Error.malformed("esds") }
        let flags = try f.u8(at: pos + 2)
        pos += 3
        if flags & 0x80 != 0 { pos += 2 }
        if flags & 0x40 != 0 {
            guard pos < es.body.upperBound else { throw MP4Error.malformed("esds") }
            pos += 1 + Int(try f.u8(at: pos))
        }
        if flags & 0x20 != 0 { pos += 2 }
        guard pos <= es.body.upperBound else { throw MP4Error.malformed("esds") }
        guard let dc = try descriptor(&pos, end: es.body.upperBound), dc.tag == 4, dc.body.count >= 13 else { return nil }
        var p = dc.body.lowerBound + 13
        while let d = try descriptor(&p, end: dc.body.upperBound) {
            if d.tag == 5 {
                let cookie = try f.bytes(d.body)
                return parseASC(cookie)
            }
            p = d.body.upperBound
        }
        return nil
    }

    private static let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050,
                                16000, 12000, 11025, 8000, 7350]

    /// AudioSpecificConfig: object type, sample rate, channels, and for HE-AAC
    /// the explicit extension rate.
    static func parseASC(_ cookie: Data) -> AACConfig? {
        var bit = 0
        func read(_ n: Int) -> Int? {
            guard bit + n <= cookie.count * 8 else { return nil }
            var v = 0
            for _ in 0..<n {
                let byte = Int(cookie[cookie.startIndex + bit / 8])
                v = v << 1 | (byte >> (7 - bit % 8)) & 1
                bit += 1
            }
            return v
        }
        func rate() -> Int? {
            guard let i = read(4) else { return nil }
            if i == 15 { return read(24) }
            return i < rates.count ? rates[i] : nil
        }
        guard var type = read(5) else { return nil }
        if type == 31 { guard let e = read(6) else { return nil }; type = 32 + e }
        guard var sr = rate(), let ch = read(4) else { return nil }
        if type == 5 || type == 29 {
            if let ext = rate() { sr = ext }
        } else if [1, 2, 3, 4, 6, 7, 17, 19, 20, 21, 22, 23].contains(type), let ga = read(3), ga & 0b010 == 0 {
            // Backward-compatible signalling after the GA config: sync 0x2b7, object
            // type 5, SBR flag, extension rate, then optionally sync 0x548 and a PS flag.
            let mark = bit
            if read(11) == 0x2b7, read(5) == 5, read(1) == 1 {
                type = 5
                if let ext = rate() { sr = ext }
                if read(11) == 0x548, read(1) == 1 { type = 29 }
            } else {
                bit = mark
            }
        }
        return AACConfig(objectType: type, sampleRate: sr, channels: ch, cookie: cookie)
    }
}
