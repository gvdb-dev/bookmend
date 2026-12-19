import Foundation

/// Writes one clean chapter list to the lists a file already has. Only the `moov` changes, and
/// when titles must change the QuickTime track gets new text samples in an `mdat` appended at
/// the end of the file. The sound is never touched.
enum ChapterMend {
    /// The `encd` box Apple writes after the text of a chapter sample: the text is UTF-8.
    static let encd = Data([0, 0, 0, 12] + Array("encd".utf8) + [0, 0, 1, 0])

    struct Plan {
        /// The chosen list, cleaned.
        let target: [Chapter]
        /// The faults mended: those of the lists that end up holding the target.
        let faults: [Fault]
        let hadQuickTime: Bool
        let hadNero: Bool
        /// The lists that must read back as the target (with titles cut to fit that list),
        /// or nil for a list that is absent or left as it is because it was refused.
        let quickTimeTarget: [Chapter]?
        let neroTarget: [Chapter]?
        /// How the QuickTime track is rewritten, or nil when it is already right, absent or refused.
        let quickTime: QuickTimeWrite?
        /// The Nero `chpl` box to write, or nil when it is already right, absent or refused.
        let nero: Data?
        let original: MP4Audio

        /// The chapter track's place among the tracks, when its chunks change.
        var changedTrack: Int? { quickTime?.position }
    }

    struct QuickTimeWrite {
        let position: Int
        /// The track's own samples to keep, in order, or nil for new samples.
        let keep: [ChapterTrack.Sample]?
    }

    /// Looks at the file and decides what to write, or refuses. Changes nothing. A list that
    /// cannot be read or written is refused on its own; the other list is still mended.
    static func prepare(_ url: URL, into outcome: inout MendOutcome) throws -> Plan? {
        switch url.pathExtension.lowercased() {
        case "m4b", "m4a": break
        case "mp3": return nil
        default: throw MP4Error.notMP4
        }
        let found = try QuickCheck.findings(for: url)
        if let stop = found.first(where: { $0.fault == .notHandled }) {
            if !outcome.refused.contains(where: { $0.0 == .notHandled }) {
                outcome.refused.append((.notHandled, stop.detail ?? stop.sentence))
            }
            return nil
        }
        guard found.contains(where: { $0.fault == .chaptersDisagree || $0.fault == .chaptersBroken }) else { return nil }

        let audio = try MP4Audio(url)
        let f = try ByteReader(url)
        let lists = try FoundLists.read(f, moov: audio.moov)
        let sound = audio.soundDuration
        let qt = lists.quickTime, neroChapters = lists.nero?.chapters
        let target = ChapterList.cleaned(
            ChapterList.chosen(quickTime: qt, nero: neroChapters, soundDuration: sound), soundDuration: sound)
        let disagree = qt.flatMap { q in neroChapters.flatMap { ChapterList.disagreement(q, $0) } } != nil

        var refusals: [(Fault, String)] = []
        /// The faults a refused list leaves in the file.
        func refuse(_ list: [Chapter]?, unreadable: Bool = false, _ why: String) {
            if unreadable || list.map({ !ChapterList.problems($0, soundDuration: sound).isEmpty }) == true {
                refusals.append((.chaptersBroken, why))
            }
            if disagree { refusals.append((.chaptersDisagree, why)) }
        }
        func refuseAll(_ why: String) -> Plan? {
            for fault in [Fault.chaptersDisagree, .chaptersBroken] where found.contains(where: { $0.fault == fault }) {
                outcome.refused.append((fault, why))
            }
            return nil
        }
        if lists.quickTimeUnreadable { refuse(nil, unreadable: true, "the QuickTime list cannot be read") }
        if lists.neroUnreadable { refuse(nil, unreadable: true, "the Nero list cannot be read") }
        if qt == nil && neroChapters == nil {
            outcome.refused += refusals
            return nil
        }
        if target.isEmpty { return refuseAll("no chapter would be left") }
        // New titles go in a box after the last one, which must then say its size. A size-0 box
        // ("to the end of the file") over 4 GB cannot say it without moving everything after it.
        if let last = try Boxes.children(of: 0..<f.count, in: f).last, try f.u32(at: last.start) == 0,
           last.size > Int(UInt32.max) {
            return refuseAll("the last box of the file has no stated size and is too large to be given one")
        }
        if !ChapterList.problems(target, soundDuration: sound).isEmpty { return refuseAll("the chapters cannot be put in order") }

        var quickTime: QuickTimeWrite?
        var quickTimeTarget: [Chapter]?
        if let track = lists.track, let qt {
            let wanted = ChapterList.cut(target, to: ChapterList.quickTimeTitleLimit)
            if ChapterList.same(qt, wanted) {
                quickTimeTarget = wanted
            } else if let why = unwritable(track, wanted, sound: sound) {
                refuse(qt, why)
            } else {
                quickTime = QuickTimeWrite(position: track.position, keep: kept(wanted, from: track, titles: qt.map(\.title)))
                quickTimeTarget = wanted
            }
        }
        var nero: Data?
        var neroTarget: [Chapter]?
        if let list = lists.nero {
            let wanted = ChapterList.cut(target, to: ChapterList.neroTitleLimit)
            if ChapterList.same(list.chapters, wanted) {
                neroTarget = wanted
            } else if let box = NeroList.box(wanted, header: list.header) {
                nero = box
                neroTarget = wanted
            } else if wanted.contains(where: { NeroList.ticks($0.start) == nil }) {
                refuse(list.chapters, "the chapter times are too large for the Nero list")
            } else {
                refuse(list.chapters, "there are too many chapters for the Nero list")
            }
        }
        // What the mend puts right: the faults of the lists that will hold the target.
        let faults = Array(Set(ChapterList.faults(quickTime: quickTimeTarget == nil ? nil : qt,
                                                  nero: neroTarget == nil ? nil : neroChapters,
                                                  soundDuration: sound).map(\.fault)))
            .sorted { $0.rawValue < $1.rawValue }
        outcome.refused += refusals
        guard quickTime != nil || nero != nil, !faults.isEmpty else { return nil }
        return Plan(target: target, faults: faults, hadQuickTime: lists.hasQuickTime, hadNero: lists.hasNero,
                    quickTimeTarget: quickTimeTarget, neroTarget: neroTarget,
                    quickTime: quickTime, nero: nero, original: audio)
    }

    /// Why the chapter track cannot be written with `target`, or nil when it can.
    private static func unwritable(_ track: ChapterTrack, _ target: [Chapter], sound: Double) -> String? {
        if let edits = track.editList, !edits.isPlain { return "chapter track has an edit list" }
        if target[0].start != 0 { return "the first chapter does not start at the beginning" }
        let scale = Double(track.timescale)
        let ticks = (target.map(\.start) + [sound]).compactMap { Int(rounding: $0 * scale) }
        // The track's length in the movie's timescale (at most 2^32 - 1) comes from the sound too.
        guard ticks.count == target.count + 1, Int(rounding: sound * Double(UInt32.max)) != nil else {
            return "the chapter times are too large for the chapter track"
        }
        if zip(ticks, ticks.dropFirst()).contains(where: { $0 >= $1 }) {
            return "the chapters are too close together for the chapter track"
        }
        return nil
    }

    /// The track's samples that hold the target's titles in order, when the target only drops
    /// or merges chapters (the one kept has the later title); nil when a title is new.
    private static func kept(_ target: [Chapter], from track: ChapterTrack, titles: [String]) -> [ChapterTrack.Sample]? {
        var out: [ChapterTrack.Sample] = []
        var k = 0
        for c in target {
            while k < titles.count, titles[k] != c.title { k += 1 }
            guard k < titles.count else { return nil }
            out.append(track.samples[k])
            k += 1
        }
        return out
    }

    // MARK: Writing

    /// The `moov` bytes with the chapter changes made, and the body of an `mdat` to append at
    /// `appendAt` (the size of the file now) when the QuickTime track gets new samples. Chunk
    /// offsets are those of the file as it is, with the `mdat` appended.
    static func rewrite(_ moov: Data, plan: Plan, appendAt: Int) throws -> (moov: Data, samples: Data?) {
        let f = ByteReader(data: moov)
        guard let top = try Boxes.children(of: 0..<f.count, in: f).first, top.type == "moov" else {
            throw MP4Error.malformed("new moov")
        }
        var changes: [MoovEdit.Change] = []
        var samples: Data?
        if let write = plan.quickTime {
            let (c, s) = try quickTimeChanges(write, plan: plan, moov: top, in: f, appendAt: appendAt)
            changes += c
            samples = s
        }
        if let nero = plan.nero {
            guard let udta = try Boxes.child("udta", of: top, in: f), let chpl = try Boxes.child("chpl", of: udta, in: f)
            else { throw MP4Error.malformed("chpl") }
            changes.append(MoovEdit.Change(range: chpl.start..<(chpl.start + chpl.size), bytes: nero, parents: [top, udta]))
        }
        var out = moov
        try MoovEdit.apply(changes, to: &out)
        return (out, samples)
    }

    private static func quickTimeChanges(_ write: QuickTimeWrite, plan: Plan, moov: Box, in f: ByteReader,
                                         appendAt: Int) throws -> ([MoovEdit.Change], Data?) {
        guard let track = try ChapterTrack.find(in: f, moov: moov, fileSize: appendAt), track.position == write.position,
              let mdia = try Boxes.child("mdia", of: track.trak, in: f),
              let minf = try Boxes.child("minf", of: mdia, in: f),
              let mvhd = try Boxes.child("mvhd", of: moov, in: f) else { throw MP4Error.malformed("chapter track") }
        let sound = plan.original.soundDuration
        let ts = Double(track.timescale)
        guard let target = plan.quickTimeTarget else { throw MP4Error.malformed("chapter target") }
        let ticks = target.compactMap { Int(rounding: $0.start * ts) }
        guard ticks.count == target.count, let end = Int(rounding: sound * ts) else { throw MP4Error.malformed("chapter times") }
        let deltas = zip(ticks, ticks.dropFirst() + [end]).map { $1 - $0 }
        guard deltas.allSatisfy({ $0 > 0 && $0 <= Int(UInt32.max) }) else { throw MP4Error.malformed("chapter times") }

        // Which bytes each sample is, where, and in which description.
        var sizes: [Int] = []
        var offsets: [Int] = []
        var descriptions: [Int] = []
        var appended: Data?
        if let keep = write.keep {
            sizes = keep.map(\.size)
            offsets = keep.map(\.offset)
            descriptions = keep.map(\.description)
        } else {
            var body = Data()
            for c in target {
                let text = ChapterList.truncated(c.title, to: ChapterList.quickTimeTitleLimit)
                var sample = Data(MoovEdit.be(UInt16(text.count)))
                sample.append(text)
                sample.append(encd)
                offsets.append(appendAt + 8 + body.count)
                sizes.append(sample.count)
                body.append(sample)
            }
            descriptions = Array(repeating: 1, count: target.count)
            appended = body
        }

        var runs: [(count: Int, delta: Int)] = []
        for d in deltas {
            if let last = runs.last, last.delta == d { runs[runs.count - 1].count += 1 } else { runs.append((1, d)) }
        }
        var stts = Data(MoovEdit.be(UInt32(runs.count)))
        for r in runs { stts.append(contentsOf: MoovEdit.be(UInt32(r.count)) + MoovEdit.be(UInt32(r.delta))) }

        var stsz = Data(MoovEdit.be(UInt32(0)) + MoovEdit.be(UInt32(sizes.count)))
        for s in sizes { stsz.append(contentsOf: MoovEdit.be(UInt32(s))) }

        // New samples go in one chunk; kept ones each in their own.
        var stsc = Data()
        var chunkOffsets: [Int] = []
        if appended != nil {
            stsc.append(contentsOf: MoovEdit.be(UInt32(1)) + MoovEdit.be(UInt32(1)) + MoovEdit.be(UInt32(sizes.count))
                        + MoovEdit.be(UInt32(1)))
            chunkOffsets = [offsets[0]]
        } else {
            var entries: [(first: Int, description: Int)] = []
            for (i, d) in descriptions.enumerated() where entries.last?.description != d { entries.append((i + 1, d)) }
            stsc.append(contentsOf: MoovEdit.be(UInt32(entries.count)))
            for e in entries {
                stsc.append(contentsOf: MoovEdit.be(UInt32(e.first)) + MoovEdit.be(UInt32(1)) + MoovEdit.be(UInt32(e.description)))
            }
            chunkOffsets = offsets
        }

        let tables = try Boxes.children(of: track.stbl.body, in: f)
        let wide = tables.contains { $0.type == "co64" } || chunkOffsets.contains { $0 > Int(UInt32.max) }
        var co = Data(MoovEdit.be(UInt32(chunkOffsets.count)))
        for o in chunkOffsets { co.append(contentsOf: wide ? MoovEdit.be(UInt64(o)) : MoovEdit.be(UInt32(o))) }

        let parents = [moov, track.trak, mdia, minf, track.stbl]
        var changes: [MoovEdit.Change] = []
        func replace(_ b: Box, with bytes: Data) {
            changes.append(MoovEdit.Change(range: b.start..<(b.start + b.size), bytes: bytes, parents: parents))
        }
        for b in tables {
            switch b.type {
            case "stts": replace(b, with: MoovEdit.fullBox("stts", stts))
            case "stsz": replace(b, with: MoovEdit.fullBox("stsz", stsz))
            case "stsc": replace(b, with: MoovEdit.fullBox("stsc", stsc))
            case "stco", "co64": replace(b, with: MoovEdit.fullBox(wide ? "co64" : "stco", co))
            // Sample numbers in these would no longer match: every chapter sample stands alone.
            case "stss", "ctts", "sdtp", "stps": replace(b, with: Data())
            default: break
            }
        }

        // The track lasts as long as the sound.
        let movieScale = Int(try f.u32(at: mvhd.body.lowerBound + (try f.u8(at: mvhd.body.lowerBound) == 1 ? 20 : 12)))
        guard let trackLength = Int(rounding: sound * Double(movieScale)) else { throw MP4Error.malformed("duration overflow") }
        let durations: [(box: Box, at: (Bool) -> Int, value: Int)] = [
            (track.tkhd, { $0 ? 28 : 20 }, trackLength),
            (track.mdhd, { $0 ? 24 : 16 }, end),
        ]
        for d in durations {
            let wideBox = try f.u8(at: d.box.body.lowerBound) == 1
            let at = d.box.body.lowerBound + d.at(wideBox)
            let width = wideBox ? 8 : 4
            guard at + width <= d.box.body.upperBound, wideBox || d.value <= Int(UInt32.max) else {
                throw MP4Error.malformed("duration overflow")
            }
            let bytes = wideBox ? Data(MoovEdit.be(UInt64(d.value))) : Data(MoovEdit.be(UInt32(d.value)))
            changes.append(MoovEdit.Change(range: at..<(at + width), bytes: bytes, parents: []))
        }
        // A plain edit list (one segment from media time 0) lasts as long as the track.
        if let edits = track.editList {
            guard edits.isPlain else { throw MP4Error.malformed("chapter track has an edit list") }
            let at = edits.box.body.lowerBound + 8
            let value = durations[0].value
            guard edits.wide || value <= Int(UInt32.max) else { throw MP4Error.malformed("duration overflow") }
            let bytes = edits.wide ? Data(MoovEdit.be(UInt64(value))) : Data(MoovEdit.be(UInt32(value)))
            changes.append(MoovEdit.Change(range: at..<(at + bytes.count), bytes: bytes, parents: []))
        }
        return (changes, appended)
    }

    /// A top-level box whose header a mend changed: its place among the top-level boxes, and
    /// its original header.
    struct ResizedHeader {
        let index: Int
        let header: Data
    }

    /// Appends an `mdat` holding `samples` to the end of `file`. A last box of size 0 ("to the
    /// end of the file") would take the new box into itself, so it is first given its real size;
    /// its old header is returned, for the undo record.
    static func append(samples: Data, to file: URL) throws -> ResizedHeader? {
        guard samples.count <= Int(UInt32.max) - 8 else { throw MP4Error.malformed("chapter samples") }
        var resized: ResizedHeader?
        var size: (at: Int, value: UInt32)?
        do { // the file read is closed here, before it is written
            let f = try ByteReader(file)
            let top = try Boxes.children(of: 0..<f.count, in: f)
            if let last = top.last, try f.u32(at: last.start) == 0 {
                guard last.size <= Int(UInt32.max) else { throw MP4Error.malformed("size-0 box too large") }
                resized = ResizedHeader(index: top.count - 1, header: try f.bytes(last.start..<(last.start + 8)))
                size = (last.start, UInt32(last.size))
            }
        }
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        if let size {
            try handle.seek(toOffset: UInt64(size.at))
            try handle.write(contentsOf: Data(MoovEdit.be(size.value)))
        }
        try handle.seekToEnd()
        try handle.write(contentsOf: MoovEdit.box("mdat", samples))
        try handle.close()
        return resized
    }

    // MARK: Verifying

    /// No list was added or lost, each list that holds the target reads back as it (starts
    /// within 1 ms), and those lists show no chapter fault. A refused list is left as it was.
    static func check(_ copy: URL, plan: Plan) throws {
        let audio = try MP4Audio(copy)
        let lists = try FoundLists.read(try ByteReader(copy), moov: audio.moov)
        guard lists.hasQuickTime == plan.hadQuickTime, lists.hasNero == plan.hadNero else {
            throw SilenceMend.VerifyError("a chapter list was added or lost")
        }
        let held: [([Chapter]?, [Chapter]?)] = [(lists.quickTime, plan.quickTimeTarget), (lists.nero?.chapters, plan.neroTarget)]
        for (list, target) in held {
            guard let target else { continue }
            guard let list, ChapterList.same(list, target) else {
                throw SilenceMend.VerifyError("the chapters do not read back as written")
            }
        }
        let faults = ChapterList.faults(quickTime: plan.quickTimeTarget == nil ? nil : lists.quickTime,
                                        nero: plan.neroTarget == nil ? nil : lists.nero?.chapters,
                                        soundDuration: audio.soundDuration)
        if !faults.isEmpty { throw SilenceMend.VerifyError("the chapters are still faulty") }
    }
}
