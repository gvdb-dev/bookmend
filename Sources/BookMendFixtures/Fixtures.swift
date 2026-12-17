import AVFoundation
import BookMend
import Foundation

public enum Fixtures {
    /// Writes a quiet 440 Hz tone as AAC in an MPEG-4 container. A tone, not silence,
    /// so decoded silence can be told from real sound.
    public static func makeAAC(at url: URL, seconds: Double, sampleRate: Double = 44100, channels: Int = 2, heAAC: Bool = false) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: heAAC ? kAudioFormatMPEG4AAC_HE : kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: (heAAC ? 32_000 : 64_000) * channels,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels))!
        let chunk: AVAudioFrameCount = 4096
        let total = Int(seconds * sampleRate)
        var written = 0
        while written < total {
            let n = min(Int(chunk), total - written)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
            buffer.frameLength = AVAudioFrameCount(n)
            for c in 0..<channels {
                let p = buffer.floatChannelData![c]
                for i in 0..<n {
                    p[i] = 0.2 * Float(sin(2 * Double.pi * 440 * Double(written + i) / sampleRate))
                }
            }
            try file.write(from: buffer)
            written += n
        }
    }
}

extension Fixtures {
    /// Overwrites each packet in the range with 0xFF bytes, in place.
    public static func corrupt(_ url: URL, packets: Range<Int>) throws {
        let table = try MP4Audio(url).packets
        guard packets.lowerBound >= 0, packets.upperBound <= table.offsets.count else {
            throw MP4Error.malformed("packets \(packets)")
        }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        for i in packets {
            try handle.seek(toOffset: UInt64(table.offsets[i]))
            try handle.write(contentsOf: Data(repeating: 0xFF, count: table.sizes[i]))
        }
    }
}

extension Fixtures {
    /// Size of the ID3v2 tag at the front of `makeMP3`, header included.
    public static let mp3TagSize = 1010

    /// A silent MPEG-1 Layer III stream built by hand (macOS has no MP3 encoder): an ID3v2.4
    /// tag, then `frames` frames of 128 kbit/s at 44.1 kHz, mono (header FF FB 90 C4, 417 bytes,
    /// 418 with the padding bit). All-zero side info and main data decode as silence.
    /// `mainDataBegin` gives chosen frames a `main_data_begin` (the first 9 bits of the side
    /// info); `stereo` uses channel mode 00 (32-byte side info) instead of mono; `junkAfter` puts that many zero bytes after chosen frames.
    public static func makeMP3(frames: Int, mainDataBegin: [Int: Int] = [:], junkAfter: [Int: Int] = [:], stereo: Bool = false) -> Data {
        var out = Data("ID3".utf8)
        out.append(contentsOf: [0x04, 0x00, 0x00])
        let body = mp3TagSize - 10
        out.append(contentsOf: [0, 0, UInt8((body >> 7) & 0x7f), UInt8(body & 0x7f)])
        out.append(Data(count: body))
        func total(_ n: Int) -> Int { 144 * 128_000 * n / 44_100 }
        for i in 0..<frames {
            let size = total(i + 1) - total(i)
            var frame = Data([0xFF, 0xFB, size > 417 ? 0x92 : 0x90, stereo ? 0x04 : 0xC4])
            frame.append(Data(count: size - 4))
            if let begin = mainDataBegin[i] {
                frame[4] = UInt8((begin >> 1) & 0xFF)
                frame[5] = UInt8((begin & 1) << 7)
            }
            out.append(frame)
            if let junk = junkAfter[i] { out.append(Data(count: junk)) }
        }
        return out
    }
}

extension Fixtures {
    /// Inserts `bytes` at `at` (an absolute offset inside the last box of `path`), grows that
    /// box and its parents, and shrinks the `free` box after `moov` by the same amount, so no
    /// chunk offset moves. `edit` runs first, on the original layout, and gets each box start.
    private static func insertInMoov(_ url: URL, path: [String], at offset: (Data, [Int]) throws -> Int,
                                     bytes: (Data, [Int]) throws -> Data, edit: (inout Data, [Int]) throws -> Void = { _, _ in }) throws {
        var data = try Data(contentsOf: url)
        func u32(_ at: Int) -> Int {
            Int(data[at]) << 24 | Int(data[at + 1]) << 16 | Int(data[at + 2]) << 8 | Int(data[at + 3])
        }
        func put(_ v: Int, at: Int) {
            for i in 0..<4 { data[at + i] = UInt8((v >> (24 - 8 * i)) & 0xFF) }
        }
        func find(_ type: String, in range: Range<Int>) throws -> (start: Int, size: Int) {
            var pos = range.lowerBound
            while pos + 8 <= range.upperBound {
                let size = u32(pos)
                guard size >= 8, pos + size <= range.upperBound else { break }
                if String(decoding: data[pos + 4..<pos + 8], as: UTF8.self) == type { return (pos, size) }
                pos += size
            }
            throw MP4Error.malformed("fixture: no \(type)")
        }
        var parents: [Int] = []
        var range = 0..<data.count
        for name in path {
            let b = try find(name, in: range)
            parents.append(b.start)
            range = (b.start + 8)..<(b.start + b.size)
        }
        let moov = (start: parents[0], size: u32(parents[0]))
        let free = try find("free", in: (moov.start + moov.size)..<data.count)
        let insertAt = try offset(data, parents)
        let extra = try bytes(data, parents)
        guard free.start == moov.start + moov.size, free.size >= 8 + extra.count else {
            throw MP4Error.malformed("fixture: no room in free")
        }
        try edit(&data, parents)
        for p in parents { put(u32(p) + extra.count, at: p) }
        data.insert(contentsOf: extra, at: insertAt)
        let freeStart = free.start + extra.count
        put(free.size - extra.count, at: freeStart)
        data.removeSubrange((freeStart + free.size - extra.count)..<(freeStart + free.size))
        try data.write(to: url)
    }

    static func be32(_ d: Data, _ at: Int) -> Int {
        Int(d[at]) << 24 | Int(d[at + 1]) << 16 | Int(d[at + 2]) << 8 | Int(d[at + 3])
    }

    private static func bytes32(_ v: Int) -> [UInt8] {
        (0..<4).map { UInt8((v >> (24 - 8 * $0)) & 0xFF) }
    }

    /// Adds a second, identical `stsd` sample entry to an AVAudioFile-written M4A. The entry
    /// is copied and appended, the count is bumped, the sizes of stsd and its parents grow,
    /// and the `free` box after `moov` shrinks by the same amount, so no chunk offset moves.
    public static func addSecondSampleEntry(_ url: URL) throws {
        let path = ["moov", "trak", "mdia", "minf", "stbl", "stsd"]
        try insertInMoov(url, path: path,
                         at: { d, p in p[5] + 16 + be32(d, p[5] + 16) },
                         bytes: { d, p in Data(d[(p[5] + 16)..<(p[5] + 16 + be32(d, p[5] + 16))]) },
                         edit: { d, p in
                             let n = be32(d, p[5] + 12) + 1
                             d.replaceSubrange((p[5] + 12)..<(p[5] + 16), with: bytes32(n))
                         })
    }

    /// Makes every chunk from `chunk` (1-based) on use sample description 2, by editing
    /// `stsc`: a new run starting at that chunk is added, and later runs switch to index 2.
    /// Needs a second sample entry (see `addSecondSampleEntry`) to be a sensible file.
    public static func useSecondDescription(from chunk: Int, _ url: URL) throws {
        let path = ["moov", "trak", "mdia", "minf", "stbl", "stsc"]
        try insertInMoov(url, path: path,
                         at: { d, p in
                             // Keep the runs in order: before the first run that starts after `chunk`.
                             let n = be32(d, p[5] + 12)
                             var index = n
                             for i in 0..<n where be32(d, p[5] + 16 + 12 * i) > chunk { index = i; break }
                             return p[5] + 16 + 12 * index
                         },
                         bytes: { d, p in
                             let n = be32(d, p[5] + 12)
                             var perChunk = 0
                             for i in 0..<n {
                                 let e = p[5] + 16 + 12 * i
                                 if be32(d, e) <= chunk { perChunk = be32(d, e + 4) }
                             }
                             return Data(bytes32(chunk) + bytes32(perChunk) + bytes32(2))
                         },
                         edit: { d, p in
                             let n = be32(d, p[5] + 12)
                             for i in 0..<n {
                                 let e = p[5] + 16 + 12 * i
                                 if be32(d, e) > chunk { d.replaceSubrange((e + 8)..<(e + 12), with: bytes32(2)) }
                             }
                             d.replaceSubrange((p[5] + 12)..<(p[5] + 16), with: bytes32(n + 1))
                         })
    }
}

extension Fixtures {
    /// Overwrites the side info and main data of each MP3 frame in the range with 0xFF bytes
    /// (the header stays, so the frame is still found), in place.
    public static func corruptMP3(_ url: URL, frames range: Range<Int>) throws {
        let frames = try MP3Audio(url).frames
        guard range.lowerBound >= 0, range.upperBound <= frames.count else {
            throw MP3Error.noFrames
        }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        for i in range {
            let f = frames[i]
            try handle.seek(toOffset: UInt64(f.offset + 4))
            try handle.write(contentsOf: Data(repeating: 0xFF, count: f.size - 4))
        }
    }
}

// MARK: Index and length

extension Fixtures {
    struct Piece { let type: String; let start: Int; let size: Int }

    static func pieces(_ d: Data, in r: Range<Int>) throws -> [Piece] {
        var out: [Piece] = []
        var pos = r.lowerBound
        while r.upperBound - pos >= 8 {
            var size = be32(d, pos)
            // Size 1: the real size follows the type, in 64 bits.
            if size == 1, r.upperBound - pos >= 16 { size = be32(d, pos + 8) << 32 | be32(d, pos + 12) }
            guard size >= 8, size <= r.upperBound - pos else { throw MP4Error.malformed("box at \(pos)") }
            let type = String(decoding: d[(d.startIndex + pos + 4)..<(d.startIndex + pos + 8)], as: UTF8.self)
            out.append(Piece(type: type, start: pos, size: size))
            pos += size
        }
        return out
    }

    static func child(_ type: String, of p: Piece, in d: Data) throws -> Piece? {
        try pieces(d, in: (p.start + 8)..<(p.start + p.size)).first { $0.type == type }
    }

    static func put(_ d: inout Data, _ v: UInt64, at: Int, bytes: Int) {
        for i in 0..<bytes { d[d.startIndex + at + i] = UInt8((v >> UInt64(8 * (bytes - 1 - i))) & 0xff) }
    }

    /// Moves the `moov` box to the end of the file, after the `mdat`, and lowers every chunk
    /// offset that pointed past it.
    public static func moveIndexToEnd(_ url: URL) throws {
        let d = try Data(contentsOf: url)
        let top = try pieces(d, in: 0..<d.count)
        guard let moov = top.first(where: { $0.type == "moov" }) else { throw MP4Error.malformed("moov") }
        var moovData = Data(d[(d.startIndex + moov.start)..<(d.startIndex + moov.start + moov.size)])
        let end = moov.start + moov.size
        for trak in try pieces(moovData, in: 8..<moovData.count) where trak.type == "trak" {
            guard let mdia = try child("mdia", of: trak, in: moovData),
                  let minf = try child("minf", of: mdia, in: moovData),
                  let stbl = try child("stbl", of: minf, in: moovData) else { continue }
            for table in try pieces(moovData, in: (stbl.start + 8)..<(stbl.start + stbl.size))
            where table.type == "stco" || table.type == "co64" {
                let wide = table.type == "co64"
                let width = wide ? 8 : 4
                let n = be32(moovData, table.start + 12)
                for i in 0..<n {
                    let at = table.start + 16 + width * i
                    var v = 0
                    for k in 0..<width { v = v << 8 | Int(moovData[moovData.startIndex + at + k]) }
                    if v >= end { v -= moov.size }
                    put(&moovData, UInt64(v), at: at, bytes: width)
                }
            }
        }
        var out = Data(d[d.startIndex..<(d.startIndex + moov.start)])
        out.append(d[(d.startIndex + end)...])
        out.append(moovData)
        try out.write(to: url)
    }

    /// Sets the duration stated by `mvhd` and the audio track's `tkhd`, and by that track's
    /// `mdhd` too when `media` is true, in place. The sound itself is not touched.
    public static func setMovieDuration(_ url: URL, seconds: Double, media: Bool = false) throws {
        var d = try Data(contentsOf: url)
        let top = try pieces(d, in: 0..<d.count)
        guard let moov = top.first(where: { $0.type == "moov" }),
              let mvhd = try child("mvhd", of: moov, in: d) else { throw MP4Error.malformed("moov/mvhd") }
        func ts(_ b: Piece) -> Int {
            let version = Int(d[d.startIndex + b.start + 8])
            return be32(d, b.start + 8 + (version == 1 ? 20 : 12))
        }
        func set(_ b: Piece, durationAt: Int, scale: Int) {
            let version = Int(d[d.startIndex + b.start + 8])
            let at = b.start + 8 + (version == 1 ? durationAt + 8 : durationAt)
            put(&d, UInt64((seconds * Double(scale)).rounded()), at: at, bytes: version == 1 ? 8 : 4)
        }
        let movieScale = ts(mvhd)
        set(mvhd, durationAt: 16, scale: movieScale)
        for trak in try pieces(d, in: (moov.start + 8)..<(moov.start + moov.size)) where trak.type == "trak" {
            guard let mdia = try child("mdia", of: trak, in: d), let hdlr = try child("hdlr", of: mdia, in: d),
                  be32(d, hdlr.start + 16) == 0x736F756E else { continue }
            if let tkhd = try child("tkhd", of: trak, in: d) { set(tkhd, durationAt: 20, scale: movieScale) }
            if media, let mdhd = try child("mdhd", of: mdia, in: d) { set(mdhd, durationAt: 16, scale: ts(mdhd)) }
        }
        try d.write(to: url)
    }
}

extension Fixtures {
    /// Changes the channel count written in the AAC configuration (`esds`), in place. Nothing
    /// else changes, so the file stays readable but claims more channels than it has.
    public static func setChannelCount(_ url: URL, channels: Int) throws {
        var d = try Data(contentsOf: url)
        let marker = Array("esds".utf8)
        guard let at = (0..<(d.count - 4)).first(where: { Array(d[(d.startIndex + $0)..<(d.startIndex + $0 + 4)]) == marker })
        else { throw MP4Error.malformed("esds") }
        var pos = at + 4 + 4 // type, version and flags
        func descriptor(_ tag: UInt8) throws -> Int {
            guard d[d.startIndex + pos] == tag else { throw MP4Error.malformed("esds") }
            pos += 1
            var len = 0
            while true {
                let b = Int(d[d.startIndex + pos])
                pos += 1
                len = len << 7 | (b & 0x7f)
                if b & 0x80 == 0 { break }
            }
            return len
        }
        _ = try descriptor(3)
        pos += 3
        _ = try descriptor(4)
        pos += 13
        _ = try descriptor(5)
        let i = d.startIndex + pos + 1
        d[i] = (d[i] & 0x87) | UInt8(channels << 3)
        try d.write(to: url)
    }
}

extension Fixtures {
    /// The 4096 distinct bytes `addTextTrack` appends to the sound box for its chunks to point at.
    public static let textTrackBytes = Data((0..<4096).map { UInt8(truncatingIfNeeded: 0xA0 + $0) })

    /// Adds a second track, with handler "text", whose chunks point at `textTrackBytes`
    /// (each chunk at one of eight places inside them, 8 bytes apart, one byte per sample). The file must be as `makeAAC` writes
    /// it: `moov`, then a `free` box with room, then the `mdat` last. Nothing else moves.
    public static func addTextTrack(_ url: URL) throws {
        let d = try Data(contentsOf: url)
        let top = try pieces(d, in: 0..<d.count)
        guard let mi = top.firstIndex(where: { $0.type == "moov" }), mi + 1 < top.count, top[mi + 1].type == "free",
              top.last?.type == "mdat", let mdat = top.last else { throw MP4Error.malformed("expected moov, free, mdat") }
        let moov = top[mi], free = top[mi + 1]
        guard let first = try pieces(d, in: (moov.start + 8)..<(moov.start + moov.size)).first(where: { $0.type == "trak" })
        else { throw MP4Error.malformed("trak") }
        var trak = Data(d[(d.startIndex + first.start)..<(d.startIndex + first.start + first.size)])
        let t = Piece(type: "trak", start: 0, size: trak.count)
        guard let tkhd = try child("tkhd", of: t, in: trak), let mdia = try child("mdia", of: t, in: trak),
              let hdlr = try child("hdlr", of: mdia, in: trak), let minf = try child("minf", of: mdia, in: trak),
              let stbl = try child("stbl", of: minf, in: trak), let stco = try child("stco", of: stbl, in: trak),
              trak[trak.startIndex + tkhd.start + 8] == 0 else { throw MP4Error.malformed("trak layout") }
        put(&trak, 99, at: tkhd.start + 8 + 12, bytes: 4)
        // One byte per sample, so a chunk is as long as its sample count and stays inside the region.
        guard let stsz = try child("stsz", of: stbl, in: trak), let stsc = try child("stsc", of: stbl, in: trak)
        else { throw MP4Error.malformed("stsz") }
        put(&trak, 1, at: stsz.start + 12, bytes: 4)
        let longest = (0..<be32(trak, stsc.start + 12)).map { be32(trak, stsc.start + 20 + 12 * $0) }.max() ?? 0
        guard longest + 56 <= textTrackBytes.count else { throw MP4Error.malformed("chunk too long") }
        for (i, c) in "text".utf8.enumerated() { trak[trak.startIndex + hdlr.start + 16 + i] = c }
        let extraStart = d.count
        for i in 0..<be32(trak, stco.start + 12) {
            put(&trak, UInt64(extraStart + 8 * (i % 8)), at: stco.start + 16 + 4 * i, bytes: 4)
        }
        guard free.size - trak.count >= 8 else { throw MP4Error.malformed("free box too small") }

        var out = Data(d[d.startIndex..<(d.startIndex + moov.start + moov.size)])
        out.append(trak)
        put(&out, UInt64(moov.size + trak.count), at: moov.start, bytes: 4)
        var freeHeader = Data(d[(d.startIndex + free.start)..<(d.startIndex + free.start + 8)])
        put(&freeHeader, UInt64(free.size - trak.count), at: 0, bytes: 4)
        out.append(freeHeader)
        out.append(Data(count: free.size - trak.count - 8))
        var rest = Data(d[(d.startIndex + mdat.start)...])
        put(&rest, UInt64(mdat.size + textTrackBytes.count), at: 0, bytes: 4)
        out.append(rest)
        out.append(textTrackBytes)
        try out.write(to: url)
    }
}
