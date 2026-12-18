import BookMend
import Foundation

// MARK: Crafted files

/// Files no encoder writes, with numbers at the edge of what their fields hold. Each must fail
/// its book, never stop the program.
extension Fixtures {
    /// Rewrites `mvhd` as version 1, with this timescale and duration. The `moov` box must be
    /// the last box of the file (see `moveIndexToEnd`), since it grows by 12 bytes.
    public static func setWideMovieHeader(_ url: URL, timescale: UInt32, duration: UInt64) throws {
        var d = try Data(contentsOf: url)
        let top = try pieces(d, in: 0..<d.count)
        guard let moov = top.last, moov.type == "moov" else { throw MP4Error.malformed("moov is not last") }
        guard let mvhd = try child("mvhd", of: moov, in: d), d[d.startIndex + mvhd.start + 8] == 0 else {
            throw MP4Error.malformed("moov/mvhd")
        }
        // Version 0: version and flags, created, modified, timescale, duration (4 bytes each), then the rest.
        let rest = d[(d.startIndex + mvhd.start + 28)..<(d.startIndex + mvhd.start + mvhd.size)]
        var wide = Data(count: 8)
        put(&wide, UInt64(mvhd.size + 12), at: 0, bytes: 4)
        wide.replaceSubrange(4..<8, with: Array("mvhd".utf8))
        wide.append(contentsOf: [1, 0, 0, 0] + [UInt8](repeating: 0, count: 16))
        var numbers = Data(count: 12)
        put(&numbers, UInt64(timescale), at: 0, bytes: 4)
        put(&numbers, duration, at: 4, bytes: 8)
        wide.append(numbers)
        wide.append(rest)
        d.replaceSubrange((d.startIndex + mvhd.start)..<(d.startIndex + mvhd.start + mvhd.size), with: wide)
        put(&d, UInt64(moov.size + 12), at: moov.start, bytes: 4)
        try d.write(to: url)
    }

    /// Makes the sound last about 10^16 seconds without making the file large: the audio
    /// track's timescale becomes 1, a `free` box of `padding` bytes is appended, and the sample
    /// tables say every byte from the first chunk to the end of the file is a one-byte sample
    /// lasting 2^32 - 1 ticks, in one chunk. The tables are rewritten in place, their boxes
    /// keeping their sizes.
    public static func stretchSound(_ url: URL, padding: Int = 4_000_000) throws {
        var d = try Data(contentsOf: url)
        let top = try pieces(d, in: 0..<d.count)
        guard let moov = top.first(where: { $0.type == "moov" }) else { throw MP4Error.malformed("moov") }
        for trak in try pieces(d, in: (moov.start + 8)..<(moov.start + moov.size)) where trak.type == "trak" {
            guard let mdia = try child("mdia", of: trak, in: d), let hdlr = try child("hdlr", of: mdia, in: d),
                  be32(d, hdlr.start + 16) == 0x736F756E,
                  let mdhd = try child("mdhd", of: mdia, in: d), d[d.startIndex + mdhd.start + 8] == 0,
                  let minf = try child("minf", of: mdia, in: d), let stbl = try child("stbl", of: minf, in: d),
                  let stts = try child("stts", of: stbl, in: d), let stsz = try child("stsz", of: stbl, in: d),
                  let stsc = try child("stsc", of: stbl, in: d), let stco = try child("stco", of: stbl, in: d),
                  stts.size >= 24, stsz.size >= 20, stsc.size >= 28, stco.size >= 20 else { continue }
            let chunk = be32(d, stco.start + 16)
            let n = d.count + padding - chunk
            func set(_ at: Int, _ v: Int) { put(&d, UInt64(v), at: at, bytes: 4) }
            set(mdhd.start + 20, 1)
            set(stts.start + 12, 1); set(stts.start + 16, n); set(stts.start + 20, 0xFFFF_FFFF)
            set(stsz.start + 12, 1); set(stsz.start + 16, n)
            set(stsc.start + 12, 1); set(stsc.start + 16, 1); set(stsc.start + 20, n); set(stsc.start + 24, 1)
            set(stco.start + 12, 1); set(stco.start + 16, chunk)
            var free = Data(count: padding)
            put(&free, UInt64(padding), at: 0, bytes: 4)
            free.replaceSubrange(4..<8, with: Array("free".utf8))
            d.append(free)
            try d.write(to: url)
            return
        }
        throw MP4Error.malformed("no audio track to stretch")
    }
}
