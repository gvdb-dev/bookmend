import Foundation

/// The parts of `moov/udta` a re-encode looks inside: the iTunes gapless item, a `----` box in
/// `meta/ilst` whose `name` is `iTunSMPB`.
enum UserData {
    /// `meta` is a full box: its children start after version and flags.
    private static func ilst(of meta: Box, in f: MappedFile) throws -> Box? {
        guard meta.body.count >= 4 else { return nil }
        return try Boxes.children(of: (meta.body.lowerBound + 4)..<meta.body.upperBound, in: f).first { $0.type == "ilst" }
    }

    static func gaplessItem(in f: MappedFile, udta: Box) throws -> Box? {
        guard let meta = try Boxes.child("meta", of: udta, in: f), let ilst = try ilst(of: meta, in: f) else { return nil }
        for item in try Boxes.children(of: ilst.body, in: f) where item.type == "----" {
            for part in try Boxes.children(of: item.body, in: f) where part.type == "name" && part.body.count >= 4 {
                if try f.bytes((part.body.lowerBound + 4)..<part.body.upperBound) == Data("iTunSMPB".utf8) { return item }
            }
        }
        return nil
    }

    /// The `udta` bytes with the gapless item `fresh.item` in place of its own, or removed when
    /// `fresh` is nil. Without one of its own, the item goes at the end of its `ilst`, in a new
    /// `ilst` at the end of its `meta`, or (with no `meta`) `fresh.meta` goes at its end.
    static func withGapless(_ udta: Data, from fresh: (item: Data, meta: Data)?) throws -> Data {
        let f = MappedFile(data: udta)
        guard let box = try Boxes.children(of: 0..<f.count, in: f).first, box.type == "udta" else {
            throw MP4Error.malformed("udta")
        }
        let meta = try Boxes.child("meta", of: box, in: f)
        let list = try meta.flatMap { try ilst(of: $0, in: f) }
        func end(_ b: Box) -> Range<Int> { (b.start + b.size)..<(b.start + b.size) }
        let change: MoovEdit.Change
        if let old = try gaplessItem(in: f, udta: box), let meta, let list {
            change = MoovEdit.Change(range: old.start..<(old.start + old.size), bytes: fresh?.item ?? Data(),
                                     parents: [box, meta, list])
        } else if let fresh {
            if let meta, let list {
                change = MoovEdit.Change(range: end(list), bytes: fresh.item, parents: [box, meta, list])
            } else if let meta {
                change = MoovEdit.Change(range: end(meta), bytes: MoovEdit.box("ilst", fresh.item), parents: [box, meta])
            } else {
                change = MoovEdit.Change(range: end(box), bytes: fresh.meta, parents: [box])
            }
        } else {
            return udta
        }
        var out = udta
        try MoovEdit.apply([change], to: &out)
        return out
    }
}
