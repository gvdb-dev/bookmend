import Foundation

/// Writes a new `moov` into a working copy of a file, keeping every chunk offset right.
enum MovieWriter {
    enum Placement {
        /// The index goes straight after `ftyp`, ahead of the sound.
        case front
        /// The index stays where it is.
        case whereItIs
    }

    private static let chunk = 4 * 1024 * 1024

    // MARK: Stated durations

    /// Where a box keeps its duration, and how wide it is.
    private struct Field { let at: Int; let wide: Bool }

    private static func version(_ b: Box, in f: MappedFile) throws -> UInt8 {
        guard b.body.count >= 4 else { throw MP4Error.malformed("duration box") }
        return try f.u8(at: b.body.lowerBound)
    }

    /// `mvhd` and `mdhd`: version 0 has timescale then duration as 32 bits, version 1 as 32 then 64.
    private static func timescaleAndDuration(_ b: Box, in f: MappedFile) throws -> (scale: Int, Field) {
        let wide = try version(b, in: f) == 1
        let scaleAt = b.body.lowerBound + (wide ? 20 : 12)
        guard b.body.count >= (wide ? 32 : 20) else { throw MP4Error.malformed("duration box") }
        return (Int(try f.u32(at: scaleAt)), Field(at: scaleAt + 4, wide: wide))
    }

    /// `tkhd`: the duration follows the track id and a reserved word.
    private static func trackDuration(_ b: Box, in f: MappedFile) throws -> Field {
        let wide = try version(b, in: f) == 1
        guard b.body.count >= (wide ? 36 : 24) else { throw MP4Error.malformed("tkhd") }
        return Field(at: b.body.lowerBound + (wide ? 28 : 20), wide: wide)
    }

    private struct Durations {
        let moov: Box
        let movie: (scale: Int, field: Field)
        let track: Field?
        let media: (scale: Int, field: Field)
    }

    private static func durations(of audio: MP4Audio, in f: MappedFile) throws -> Durations {
        let moov = audio.moov
        guard let mvhd = try Boxes.child("mvhd", of: moov, in: f) else { throw MP4Error.malformed("moov/mvhd") }
        guard let (trak, mdia) = try MP4Audio.audioTrack(of: moov, in: f),
              let mdhd = try Boxes.child("mdhd", of: mdia, in: f) else { throw MP4Error.noAudioTrack }
        let movie = try timescaleAndDuration(mvhd, in: f)
        let media = try timescaleAndDuration(mdhd, in: f)
        let track = try Boxes.child("tkhd", of: trak, in: f).map { try trackDuration($0, in: f) }
        return Durations(moov: moov, movie: (movie.scale, movie.1), track: track, media: (media.scale, media.1))
    }

    private static func read(_ field: Field, in f: MappedFile) throws -> UInt64 {
        field.wide ? try f.u64(at: field.at) : UInt64(try f.u32(at: field.at))
    }

    /// The seconds stated by `mvhd`, the audio `tkhd` and the audio `mdhd`.
    static func statedDurations(of audio: MP4Audio) throws -> [Double] {
        let f = try MappedFile(audio.source)
        let d = try durations(of: audio, in: f)
        var out = [Double(try read(d.movie.field, in: f)) / Double(d.movie.scale)]
        if let track = d.track { out.append(Double(try read(track, in: f)) / Double(d.movie.scale)) }
        out.append(Double(try read(d.media.field, in: f)) / Double(d.media.scale))
        return out
    }

    /// The whole `moov` box of `audio`'s file, with the three stated durations set to `seconds`
    /// each in its own timescale. Chunk offsets are as they are in the file.
    static func movieBox(_ audio: MP4Audio, settingDurationsTo seconds: Double) throws -> Data {
        let f = try MappedFile(audio.source)
        let d = try durations(of: audio, in: f)
        var data = try f.bytes(d.moov.start..<(d.moov.start + d.moov.size))
        func set(_ field: Field, scale: Int) throws {
            let ticks = (seconds * Double(scale)).rounded()
            guard ticks >= 0, ticks < 1.8e19 else { throw MP4Error.malformed("duration overflow") }
            let value = UInt64(ticks)
            let width = field.wide ? 8 : 4
            guard width == 8 || value <= UInt64(UInt32.max) else { throw MP4Error.malformed("duration overflow") }
            for i in 0..<width {
                data[data.startIndex + field.at - d.moov.start + i] = UInt8((value >> UInt64(8 * (width - 1 - i))) & 0xff)
            }
        }
        try set(d.movie.field, scale: d.movie.scale)
        if let track = d.track { try set(track, scale: d.movie.scale) }
        try set(d.media.field, scale: d.media.scale)
        return data
    }

    // MARK: Chunk offsets

    /// Replaces every entry of every `stco` and `co64` in the `moov` bytes by `map(entry)`.
    /// An `stco` entry that would pass 2^32 is refused.
    static func shiftChunkOffsets(in moov: inout Data, by map: (Int) throws -> Int) throws {
        let f = MappedFile(data: moov)
        var tables: [(start: Int, count: Int, wide: Bool)] = []
        for top in try Boxes.children(of: 0..<f.count, in: f) where top.type == "moov" {
            for trak in try Boxes.children(of: top.body, in: f) where trak.type == "trak" {
                guard let mdia = try Boxes.child("mdia", of: trak, in: f),
                      let minf = try Boxes.child("minf", of: mdia, in: f),
                      let stbl = try Boxes.child("stbl", of: minf, in: f) else { continue }
                for table in try Boxes.children(of: stbl.body, in: f) where table.type == "stco" || table.type == "co64" {
                    let wide = table.type == "co64"
                    guard table.body.count >= 8 else { throw MP4Error.malformed(table.type) }
                    let n = Int(try f.u32(at: table.body.lowerBound + 4))
                    guard n <= (table.body.count - 8) / (wide ? 8 : 4) else { throw MP4Error.malformed(table.type) }
                    tables.append((table.body.lowerBound + 8, n, wide))
                }
            }
        }
        for t in tables {
            let width = t.wide ? 8 : 4
            for i in 0..<t.count {
                let at = t.start + i * width
                let old = t.wide ? Int(clamping: try f.u64(at: at)) : Int(try f.u32(at: at))
                let new = try map(old)
                guard new >= 0 else { throw MP4Error.malformed("chunk offset") }
                guard t.wide || new <= Int(UInt32.max) else { throw MP4Error.malformed("stco overflow") }
                for k in 0..<width {
                    moov[moov.startIndex + at + k] = UInt8((UInt64(new) >> UInt64(8 * (width - 1 - k))) & 0xff)
                }
            }
        }
    }

    /// Where every chunk of every track starts and how long it is (from `stsc` and `stsz`), in
    /// track order, and whether the track is the audio.
    static func chunks(in f: MappedFile, moov: Box) throws -> [(isAudio: Bool, chunks: [(start: Int, length: Int)])] {
        let audioStart = try MP4Audio.audioTrack(of: moov, in: f)?.trak.start
        var tracks: [(isAudio: Bool, chunks: [(start: Int, length: Int)])] = []
        for trak in try Boxes.children(of: moov.body, in: f) where trak.type == "trak" {
            var out: [(start: Int, length: Int)] = []
            if let mdia = try Boxes.child("mdia", of: trak, in: f),
               let minf = try Boxes.child("minf", of: mdia, in: f),
               let stbl = try Boxes.child("stbl", of: minf, in: f) {
                let tables = try Boxes.children(of: stbl.body, in: f)
                var starts: [Int] = []
                for table in tables where table.type == "stco" || table.type == "co64" {
                    let wide = table.type == "co64"
                    guard table.body.count >= 8 else { throw MP4Error.malformed(table.type) }
                    let n = Int(try f.u32(at: table.body.lowerBound + 4))
                    guard n <= (table.body.count - 8) / (wide ? 8 : 4) else { throw MP4Error.malformed(table.type) }
                    for i in 0..<n {
                        let at = table.body.lowerBound + 8 + i * (wide ? 8 : 4)
                        starts.append(wide ? Int(clamping: try f.u64(at: at)) : Int(try f.u32(at: at)))
                    }
                }
                let lengths = try chunkLengths(count: starts.count, stsc: tables.first { $0.type == "stsc" },
                                               stsz: tables.first { $0.type == "stsz" }, in: f)
                out = zip(starts, lengths).map { (start: $0, length: $1) }
            }
            tracks.append((trak.start == audioStart, out))
        }
        return tracks
    }

    private static func chunkLengths(count: Int, stsc: Box?, stsz: Box?, in f: MappedFile) throws -> [Int] {
        guard let stsc, let stsz, stsc.body.count >= 8, stsz.body.count >= 12 else {
            return Array(repeating: 0, count: count)
        }
        let runs = Int(try f.u32(at: stsc.body.lowerBound + 4))
        guard runs <= (stsc.body.count - 8) / 12 else { throw MP4Error.malformed("stsc") }
        var map: [(first: Int, perChunk: Int)] = []
        for i in 0..<runs {
            let p = stsc.body.lowerBound + 8 + i * 12
            map.append((Int(try f.u32(at: p)), Int(try f.u32(at: p + 4))))
        }
        let fixed = Int(try f.u32(at: stsz.body.lowerBound + 4))
        let n = Int(try f.u32(at: stsz.body.lowerBound + 8))
        guard fixed != 0 || n <= (stsz.body.count - 12) / 4 else { throw MP4Error.malformed("stsz") }
        var lengths: [Int] = []
        var sample = 0
        var run = 0
        for c in 0..<count {
            while run + 1 < map.count, map[run + 1].first <= c + 1 { run += 1 }
            let per = map.isEmpty ? 0 : map[run].perChunk
            // A crafted table can say more bytes than an Int holds: that fails the book.
            let here = min(per, max(0, n - sample))
            var total = 0
            if fixed != 0 {
                let (product, over) = here.multipliedReportingOverflow(by: fixed)
                guard !over else { throw MP4Error.malformed("stsz") }
                total = product
                sample += here
            } else {
                for _ in 0..<here {
                    let (sum, over) = total.addingReportingOverflow(Int(try f.u32(at: stsz.body.lowerBound + 12 + sample * 4)))
                    guard !over else { throw MP4Error.malformed("stsz") }
                    total = sum
                    sample += 1
                }
            }
            lengths.append(total)
        }
        return lengths
    }

    // MARK: Writing

    private enum Piece {
        case copy(Range<Int>)
        case data(Data)
    }

    /// Puts `moov` (a whole box whose chunk offsets are those of the file as it is) into `copy`,
    /// which must be a working copy: it is changed in place. Returns the original top-level
    /// layout for an undo record: `stored` is nil for a box whose bytes are the same in the
    /// result, and the original bytes for the `moov` and for a `free` box that was resized.
    ///
    /// Where the index stays: a same-size `moov` is written over the old one; a larger or smaller
    /// one uses the `free` box that follows it if the rest fits; otherwise the file is rewritten
    /// with every later chunk offset moved. Sound is never held in memory: boxes are streamed in
    /// 4 MB pieces.
    ///
    /// `fileType`, a whole `ftyp` box, takes the place of the file's own when given and
    /// different; the file is then rewritten, with every chunk offset moved.
    @discardableResult
    static func write(moov newMoov: Data, into copy: URL, placement: Placement, fileType: Data? = nil) throws -> [UndoBox] {
        guard newMoov.count >= 8,
              Int(MappedFile(data: newMoov).u32OrZero(at: 0)) == newMoov.count,
              Array(newMoov[(newMoov.startIndex + 4)..<(newMoov.startIndex + 8)]) == Array("moov".utf8)
        else { throw MP4Error.malformed("new moov") }

        let f = try MappedFile(copy)
        let top = try Boxes.children(of: 0..<f.count, in: f)
        guard let last = top.last, last.start + last.size == f.count else { throw MP4Error.malformed("bytes after the last box") }
        guard let mi = top.firstIndex(where: { $0.type == "moov" }) else { throw MP4Error.malformed("moov") }
        let old = top[mi]
        let originalMoov = try f.bytes(old.start..<(old.start + old.size))
        var layout = top.map { UndoBox(type: $0.type) }
        layout[mi].stored = originalMoov

        let toFront = placement == .front && (top.first { $0.type == "mdat" }.map { old.start > $0.start } ?? false)
        var newType: Data?
        if let fileType {
            guard fileType.count >= 8, Int(MappedFile(data: fileType).u32OrZero(at: 0)) == fileType.count,
                  Array(fileType[(fileType.startIndex + 4)..<(fileType.startIndex + 8)]) == Array("ftyp".utf8),
                  top.first?.type == "ftyp" else { throw MP4Error.malformed("new ftyp") }
            if try f.bytes(top[0].start..<(top[0].start + top[0].size)) != fileType {
                newType = fileType
                layout[0].stored = try f.bytes(top[0].start..<(top[0].start + top[0].size))
            }
        }
        if !toFront && newType == nil {
            if newMoov.count == old.size {
                try overwrite(copy, [(old.start, newMoov)])
                return layout
            }
            if mi + 1 < top.count, top[mi + 1].type == "free" {
                let free = top[mi + 1]
                let freeSize = free.size + old.size - newMoov.count
                if freeSize >= free.headerSize {
                    var header = Data()
                    if free.headerSize == 16 {
                        header.append(contentsOf: [0, 0, 0, 1] + Array("free".utf8))
                        header.append(contentsOf: bigEndian(UInt64(freeSize)))
                    } else {
                        header.append(contentsOf: bigEndian(UInt32(clamping: freeSize)))
                        header.append(contentsOf: Array("free".utf8))
                    }
                    guard free.headerSize == 16 || freeSize <= Int(UInt32.max) else { throw MP4Error.malformed("free") }
                    layout[mi + 1].stored = try f.bytes(free.start..<(free.start + free.size))
                    try overwrite(copy, [(old.start, newMoov), (old.start + newMoov.count, header)])
                    return layout
                }
            }
        }

        // A rewrite. Work out the new order of boxes, and where each one lands.
        var order: [Int] = []
        if toFront {
            guard top[0].type == "ftyp" else { throw MP4Error.malformed("ftyp") }
            order = [0, mi] + top.indices.filter { $0 != 0 && $0 != mi }
        } else {
            order = Array(top.indices)
        }
        var pieces: [Piece] = []
        var moves: [(range: Range<Int>, shift: Int)] = []
        var pos = 0
        for i in order {
            let box = top[i]
            if i == mi {
                pieces.append(.data(newMoov))
                pos += newMoov.count
            } else if i == 0, let newType {
                pieces.append(.data(newType))
                pos += newType.count
            } else {
                pieces.append(.copy(box.start..<(box.start + box.size)))
                moves.append((box.start..<(box.start + box.size), pos - box.start))
                pos += box.size
            }
        }
        var shifted = newMoov
        try shiftChunkOffsets(in: &shifted) { offset in
            if let m = moves.first(where: { $0.range.contains(offset) }) { return offset + m.shift }
            if let m = moves.first(where: { $0.range.upperBound == offset }) { return offset + m.shift }
            throw MP4Error.malformed("chunk offset outside the boxes")
        }
        pieces = pieces.enumerated().map { k, piece in order[k] == mi ? .data(shifted) : piece }
        try rewrite(copy, from: f, pieces: pieces)
        return layout
    }

    private static func bigEndian<T: FixedWidthInteger>(_ v: T) -> [UInt8] {
        withUnsafeBytes(of: v.bigEndian, Array.init)
    }

    private static func overwrite(_ file: URL, _ writes: [(Int, Data)]) throws {
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        for (offset, data) in writes {
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: data)
        }
        try handle.close()
    }

    /// Writes the pieces to a new file beside `copy`, then puts it in the place of `copy`.
    private static func rewrite(_ copy: URL, from f: MappedFile, pieces: [Piece]) throws {
        let rebuilt = copy.appendingPathExtension("rebuild")
        do {
            guard FileManager.default.createFile(atPath: rebuilt.path, contents: nil) else {
                throw SafeUpdateError.locked(rebuilt.lastPathComponent)
            }
            let out = try FileHandle(forWritingTo: rebuilt)
            defer { try? out.close() }
            for piece in pieces {
                switch piece {
                case .data(let d):
                    try out.write(contentsOf: d)
                case .copy(let r):
                    var pos = r.lowerBound
                    while pos < r.upperBound {
                        let end = min(pos + chunk, r.upperBound)
                        try autoreleasepool { try out.write(contentsOf: try f.bytes(pos..<end)) }
                        pos = end
                    }
                }
            }
            try out.close()
            try SafeUpdate.copyAttributes(from: copy, to: rebuilt)
            try FileManager.default.removeItem(at: copy)
            try FileManager.default.moveItem(at: rebuilt, to: copy)
        } catch {
            if !SafeUpdate.discard(rebuilt) { throw SafeUpdateError.cleanupFailed(rebuilt.path, after: "\(error)") }
            throw error
        }
    }
}

private extension MappedFile {
    func u32OrZero(at: Int) -> UInt32 { (try? u32(at: at)) ?? 0 }
}
