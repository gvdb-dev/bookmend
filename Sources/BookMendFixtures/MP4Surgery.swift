import Foundation

/// Byte-level edits of MP4 files, for building awkward fixtures in tests.
public enum MP4Surgery {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    private struct Located { let start: Int; let size: Int; let type: String }

    private static func be32(_ d: Data, _ at: Int) -> Int {
        (0..<4).reduce(0) { $0 << 8 | Int(d[d.startIndex + at + $1]) }
    }

    private static func put32(_ d: inout Data, _ at: Int, _ v: Int) {
        for i in 0..<4 { d[d.startIndex + at + i] = UInt8((v >> (8 * (3 - i))) & 0xff) }
    }

    private static func boxes(_ d: Data, in r: Range<Int>) throws -> [Located] {
        var out: [Located] = []
        var pos = r.lowerBound
        while r.upperBound - pos >= 8 {
            let size = be32(d, pos)
            guard size >= 8, size <= r.upperBound - pos else { throw Failure(description: "unsupported box size at \(pos)") }
            let type = String(decoding: d[(d.startIndex + pos + 4)..<(d.startIndex + pos + 8)], as: UTF8.self)
            out.append(Located(start: pos, size: size, type: type))
            pos += size
        }
        return out
    }

    /// Rewrites `stco` as `co64` without moving any chunk offset: the `free` box
    /// after `moov` gives up the extra bytes, and every parent of `stco` grows.
    public static func convertStcoToCo64(from source: URL, to dest: URL) throws {
        var d = try Data(contentsOf: source)
        let top = try boxes(d, in: 0..<d.count)
        guard let moovIdx = top.firstIndex(where: { $0.type == "moov" }),
              moovIdx + 1 < top.count, top[moovIdx + 1].type == "free" else {
            throw Failure(description: "expected moov followed by free")
        }
        var chain: [Located] = [top[moovIdx]]
        for name in ["trak", "mdia", "minf", "stbl", "stco"] {
            let p = chain.last!
            let headerLen = 8
            guard let next = try boxes(d, in: (p.start + headerLen)..<(p.start + p.size)).first(where: { $0.type == name }) else {
                throw Failure(description: "no \(name)")
            }
            chain.append(next)
        }
        let stco = chain.removeLast()
        let n = be32(d, stco.start + 12)
        let extra = 4 * n
        let free = top[moovIdx + 1]
        guard free.size - extra >= 8 else { throw Failure(description: "free box too small") }

        var co64 = Data()
        co64.append(contentsOf: [0, 0, 0, 0])
        co64.append(contentsOf: Array("co64".utf8))
        co64.append(contentsOf: [0, 0, 0, 0])
        co64.append(d[(d.startIndex + stco.start + 12)..<(d.startIndex + stco.start + 16)])
        put32(&co64, 0, 16 + 8 * n)
        for i in 0..<n {
            co64.append(contentsOf: [0, 0, 0, 0])
            co64.append(d[(d.startIndex + stco.start + 16 + 4 * i)..<(d.startIndex + stco.start + 20 + 4 * i)])
        }

        var out = Data()
        out.append(d[d.startIndex..<(d.startIndex + stco.start)])
        out.append(co64)
        out.append(d[(d.startIndex + stco.start + stco.size)..<(d.startIndex + free.start)])
        var freeHeader = Data(d[(d.startIndex + free.start)..<(d.startIndex + free.start + 8)])
        put32(&freeHeader, 0, free.size - extra)
        out.append(freeHeader)
        out.append(Data(count: free.size - extra - 8))
        out.append(d[(d.startIndex + free.start + free.size)...])
        for parent in chain { put32(&out, parent.start, parent.size + extra) }
        d = out
        try d.write(to: dest)
    }

    /// Appends an empty top-level `moof` box.
    public static func appendMoof(from source: URL, to dest: URL) throws {
        var d = try Data(contentsOf: source)
        d.append(contentsOf: [0, 0, 0, 8] + Array("moof".utf8))
        try d.write(to: dest)
    }
}
