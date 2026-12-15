import Foundation

public enum MP4Error: Error, Equatable {
    case notMP4, fragmented, noAudioTrack, malformed(String)
}

struct Box {
    let type: String
    let start: Int
    let size: Int
    let headerSize: Int
    var body: Range<Int> { (start + headerSize)..<(start + size) }
}

enum Boxes {
    static let maxDepth = 16

    /// The boxes directly inside `range`. Size 0 runs to the end of the range,
    /// size 1 means a 64-bit size follows the type.
    static func children(of range: Range<Int>, in f: MappedFile) throws -> [Box] {
        guard range.lowerBound >= 0, range.upperBound <= f.count else {
            throw MP4Error.malformed("range \(range)")
        }
        var out: [Box] = []
        var pos = range.lowerBound
        while range.upperBound - pos >= 8 {
            let size32 = Int(try f.u32(at: pos))
            let typeBytes = try f.bytes((pos + 4)..<(pos + 8))
            let type = String(decoding: typeBytes.map { $0 < 0x20 || $0 > 0x7e ? UInt8(ascii: "?") : $0 }, as: UTF8.self)
            var header = 8
            var size = size32
            if size32 == 1 {
                guard range.upperBound - pos >= 16 else { throw MP4Error.malformed(type) }
                let big = try f.u64(at: pos + 8)
                guard big <= UInt64(Int.max) else { throw MP4Error.malformed(type) }
                size = Int(big)
                header = 16
            } else if size32 == 0 {
                size = range.upperBound - pos
            }
            guard size >= header, size <= range.upperBound - pos else {
                throw MP4Error.malformed(type)
            }
            out.append(Box(type: type, start: pos, size: size, headerSize: header))
            pos += size
        }
        return out
    }

    /// Follows `path` (first match at each level) from the top of the file.
    static func find(_ path: [String], in f: MappedFile) throws -> Box? {
        guard path.count <= maxDepth else { throw MP4Error.malformed(path.joined(separator: "/")) }
        var range = 0..<f.count
        var found: Box?
        for name in path {
            guard let b = try children(of: range, in: f).first(where: { $0.type == name }) else { return nil }
            found = b
            range = b.body
        }
        return found
    }

    /// First child of `parent` with the given type.
    static func child(_ type: String, of parent: Box, in f: MappedFile) throws -> Box? {
        try children(of: parent.body, in: f).first { $0.type == type }
    }
}
