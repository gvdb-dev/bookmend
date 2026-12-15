import Foundation

/// Edits to the bytes of a whole `moov` box held in memory: replacing or inserting boxes, with
/// the size of every enclosing box kept right.
enum MoovEdit {
    /// Replace `range` (offsets in the `moov` bytes) by `bytes`; every box in `parents` contains
    /// the range and grows or shrinks by the difference. An empty range inserts.
    struct Change {
        let range: Range<Int>
        let bytes: Data
        let parents: [Box]
    }

    /// Applies the changes, last first, so the offsets of the others stay valid. Ranges must not
    /// overlap.
    static func apply(_ changes: [Change], to data: inout Data) throws {
        let sorted = changes.sorted { $0.range.lowerBound > $1.range.lowerBound }
        for (a, b) in zip(sorted, sorted.dropFirst()) where b.range.upperBound > a.range.lowerBound {
            throw MP4Error.malformed("overlapping edits")
        }
        for change in sorted {
            guard change.range.lowerBound >= 0, change.range.upperBound <= data.count else {
                throw MP4Error.malformed("edit outside the index")
            }
            let delta = change.bytes.count - change.range.count
            for parent in change.parents {
                guard parent.start <= change.range.lowerBound, change.range.upperBound <= parent.start + parent.size else {
                    throw MP4Error.malformed("edit outside \(parent.type)")
                }
                try grow(parent, by: delta, in: &data)
            }
            let s = data.startIndex
            data.replaceSubrange((s + change.range.lowerBound)..<(s + change.range.upperBound), with: change.bytes)
        }
    }

    private static func grow(_ box: Box, by delta: Int, in data: inout Data) throws {
        let f = MappedFile(data: data)
        if box.headerSize == 16 {
            let size = Int(try f.u64(at: box.start + 8)) + delta
            guard size >= 16 else { throw MP4Error.malformed(box.type) }
            put(UInt64(size), width: 8, at: box.start + 8, in: &data)
        } else {
            let old = Int(try f.u32(at: box.start))
            guard old != 0 else { throw MP4Error.malformed("\(box.type) runs to the end") }
            let size = old + delta
            guard size >= 8, size <= Int(UInt32.max) else { throw MP4Error.malformed("\(box.type) size") }
            put(UInt64(size), width: 4, at: box.start, in: &data)
        }
    }

    /// Writes `value` big-endian in `width` bytes at `at`.
    static func put(_ value: UInt64, width: Int, at: Int, in data: inout Data) {
        for i in 0..<width {
            data[data.startIndex + at + i] = UInt8((value >> UInt64(8 * (width - 1 - i))) & 0xff)
        }
    }

    /// A box of the given type around `body`.
    static func box(_ type: String, _ body: Data) -> Data {
        var out = Data()
        out.append(contentsOf: be(UInt32(8 + body.count)))
        out.append(contentsOf: Array(type.utf8))
        out.append(body)
        return out
    }

    /// A full box: version, flags, then `body`.
    static func fullBox(_ type: String, version: UInt8 = 0, flags: UInt32 = 0, _ body: Data) -> Data {
        var inner = Data([version])
        inner.append(contentsOf: be(flags).dropFirst())
        inner.append(body)
        return box(type, inner)
    }

    static func be<T: FixedWidthInteger>(_ v: T) -> [UInt8] {
        withUnsafeBytes(of: v.bigEndian, Array.init)
    }
}
