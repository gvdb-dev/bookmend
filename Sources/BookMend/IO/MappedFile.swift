import Foundation

/// A read-only, memory-mapped file. Reads are big-endian and bounds-checked,
/// so damaged files throw instead of trapping.
struct MappedFile {
    private let data: Data
    let count: Int

    init(_ url: URL) throws {
        data = try Data(contentsOf: url, options: .alwaysMapped)
        count = data.count
    }

    /// Reads from bytes already in memory (a box being built), with the same checks.
    init(data: Data) {
        self.data = data
        count = data.count
    }

    private func check(_ at: Int, _ n: Int) throws {
        guard at >= 0, n >= 0, at <= count, n <= count - at else {
            throw MP4Error.malformed("read \(n) bytes at \(at) of \(count)")
        }
    }

    func u8(at: Int) throws -> UInt8 {
        try check(at, 1)
        return data[data.startIndex + at]
    }

    func u16(at: Int) throws -> UInt16 {
        try check(at, 2)
        return try UInt16(u8(at: at)) << 8 | UInt16(u8(at: at + 1))
    }

    func u32(at: Int) throws -> UInt32 {
        try check(at, 4)
        return data.withUnsafeBytes { raw in
            UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt32.self))
        }
    }

    func u64(at: Int) throws -> UInt64 {
        try check(at, 8)
        return data.withUnsafeBytes { raw in
            UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt64.self))
        }
    }

    /// A copy of the bytes in the range.
    func bytes(_ r: Range<Int>) throws -> Data {
        try check(r.lowerBound, r.count)
        let s = data.startIndex + r.lowerBound
        return Data(data[s..<s + r.count])
    }

    /// Hands the bytes of the range to `body` in pieces of at most `size` bytes, in order,
    /// without copying the file into memory.
    func forEachPiece(of r: Range<Int>, size: Int = 1 << 20, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        try check(r.lowerBound, r.count)
        try data.withUnsafeBytes { raw in
            var pos = r.lowerBound
            while pos < r.upperBound {
                let n = min(size, r.upperBound - pos)
                try body(UnsafeRawBufferPointer(rebasing: raw[pos..<(pos + n)]))
                pos += n
            }
        }
    }
}
