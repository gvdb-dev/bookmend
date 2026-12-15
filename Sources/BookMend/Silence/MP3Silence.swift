import Foundation

enum MP3Silence {
    /// A silent frame of exactly `like.size` bytes: the same header with the protection
    /// bit set (no CRC), then zeros. A CRC frame loses its 2 CRC bytes and gets 2 zero
    /// bytes at the end, so the size is unchanged. All-zero side info means
    /// `main_data_begin` 0 and `part2_3_length` 0.
    static func frame(like: MP3Frame, in f: MappedFile) -> Data {
        var header = (try? f.u32(at: like.offset)) ?? like.header
        header |= 0x0001_0000
        var out = Data()
        withUnsafeBytes(of: header.bigEndian) { out.append(contentsOf: $0) }
        out.append(Data(count: max(like.size - 4, 0)))
        return out
    }
}
