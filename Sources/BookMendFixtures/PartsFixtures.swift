import BookMend
import Foundation

// MARK: Track and disc numbers

extension Fixtures {
    /// Writes `trkn` (and `disk`, when `disc` is given) into `moov/udta/meta/ilst` of an M4A or
    /// M4B, making the `udta`, `meta` or `ilst` when the file has none. Items already there stay.
    public static func setMP4TrackNumbers(_ url: URL, track: Int, total: Int = 0, disc: Int? = nil, discTotal: Int = 0) throws {
        func item(_ type: String, _ values: [Int]) -> Data {
            let payload = Data(values.flatMap { u16($0) })
            let data = fullBox("data", flags: 0, Data(u32(0)) + payload)
            return box(type, data)
        }
        var items = item("trkn", [0, track, total, 0])
        if let disc { items += item("disk", [0, disc, discTotal]) }
        try addMP4Items(url, items)
    }

    /// Writes the album (`©alb`) into `moov/udta/meta/ilst`, as `setMP4TrackNumbers` writes numbers.
    public static func setMP4Album(_ url: URL, _ album: String) throws {
        let data = fullBox("data", flags: 1, Data(u32(0)) + Data(album.utf8))
        var item = Data(u32(8 + data.count)) + Data([0xA9]) + Data("alb".utf8)
        item += data
        try addMP4Items(url, item)
    }

    /// Adds `items` to the `ilst` of the file's `moov`, making the `udta`, `meta` or `ilst`
    /// when the file has none.
    private static func addMP4Items(_ url: URL, _ items: Data) throws {
        var moov = try movie(url)
        let top = Piece(type: "moov", start: 0, size: moov.count)
        func end(_ p: Piece) -> Range<Int> { (p.start + p.size)..<(p.start + p.size) }
        if let udta = try child("udta", of: top, in: moov) {
            if let meta = try child("meta", of: udta, in: moov) {
                let inside = try pieces(moov, in: (meta.start + 12)..<(meta.start + meta.size))
                if let ilst = inside.first(where: { $0.type == "ilst" }) {
                    edit(&moov, [(end(ilst), items, [top, udta, meta, ilst])])
                } else {
                    edit(&moov, [(end(meta), box("ilst", items), [top, udta, meta])])
                }
            } else {
                edit(&moov, [(end(udta), fullBox("meta", box("ilst", items)), [top, udta])])
            }
        } else {
            edit(&moov, [(moov.count..<moov.count, box("udta", fullBox("meta", box("ilst", items))), [top])])
        }
        try FixtureSupport.write(moov: moov, into: url)
    }

    /// Replaces the ID3v2 tag at the front of an MP3 made by `makeMP3` with one of the same size
    /// that holds `TRCK` and `TPOS` text frames (for example "3/12"), version 2.3 or 2.4. The
    /// sound is not touched, so two files with different tags can have the same sound.
    public static func setID3Numbers(_ url: URL, track: String?, disc: String? = nil, version: Int = 4) throws {
        precondition(version == 3 || version == 4)
        func frame(_ id: String, _ text: String) -> Data { id3TextFrame(id, text, version: version) }
        var frames = Data()
        if let track { frames += frame("TRCK", track) }
        if let disc { frames += frame("TPOS", disc) }
        try replaceID3Tag(url, version: version, frames: frames)
    }

    /// As `setID3Numbers`, with a `TALB` text frame.
    public static func setID3Album(_ url: URL, _ album: String, version: Int = 4) throws {
        precondition(version == 3 || version == 4)
        try replaceID3Tag(url, version: version, frames: id3TextFrame("TALB", album, version: version))
    }

    private static func id3TextFrame(_ id: String, _ text: String, version: Int) -> Data {
        let payload = Data([version == 4 ? 3 : 0]) + Data(text.utf8)
        let size = payload.count
        var sizeBytes: [UInt8] = u32(size)
        if version == 4 {
            sizeBytes = [UInt8((size >> 21) & 0x7f), UInt8((size >> 14) & 0x7f), UInt8((size >> 7) & 0x7f), UInt8(size & 0x7f)]
        }
        return Data(id.utf8) + Data(sizeBytes) + Data([0, 0]) + payload
    }

    private static func replaceID3Tag(_ url: URL, version: Int, frames: Data) throws {
        var data = try Data(contentsOf: url)
        guard data.count >= 10, data.prefix(3) == Data("ID3".utf8) else { throw MP3Error.noFrames }
        let body = data[6..<10].reduce(0) { $0 << 7 | Int($1) }
        let tagSize = 10 + body
        guard frames.count <= body else { throw MP3Error.noFrames }
        var tag = Data("ID3".utf8) + Data([UInt8(version), 0, 0]) + data[6..<10]
        tag += frames
        tag += Data(count: body - frames.count)
        data.replaceSubrange(0..<tagSize, with: tag)
        try data.write(to: url)
    }
}
