import Foundation

/// Writes one clean chapter list to the lists a file already has. Only the `moov` changes, and
/// when titles must change the QuickTime track gets new text samples in an `mdat` appended at
/// the end of the file. The sound is never touched.
enum ChapterMend {
    /// The `encd` box Apple writes after the text of a chapter sample: the text is UTF-8.
    private static let encd = Data([0, 0, 0, 12] + Array("encd".utf8) + [0, 0, 1, 0])

    struct Plan {
        let target: [Chapter]
        let faults: [Fault]
        let hadQuickTime: Bool
        let hadNero: Bool
        /// How the QuickTime track is rewritten, or nil when it is already right (or absent).
        let quickTime: QuickTimeWrite?
        /// The Nero `chpl` box to write, or nil when it is already right (or absent).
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

    /// Looks at the file and decides what to write, or refuses. Changes nothing.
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
        var faults: [Fault] = []
        for fault in [Fault.chaptersDisagree, .chaptersBroken] where found.contains(where: { $0.fault == fault }) {
            faults.append(fault)
        }
        guard !faults.isEmpty else { return nil }

        let audio = try MP4Audio(url)
        let f = try MappedFile(url)
        let track = try ChapterTrack.find(in: f, moov: audio.moov)
        let qt = try track?.chapters(in: f)
        let neroList = try NeroList.find(in: f, moov: audio.moov)
        let sound = audio.soundDuration
        let target = ChapterList.cleaned(
            ChapterList.chosen(quickTime: qt, nero: neroList?.chapters, soundDuration: sound), soundDuration: sound)

        func refuse(_ why: String) -> Plan? {
            for fault in faults { outcome.refused.append((fault, why)) }
            return nil
        }
        if target.isEmpty { return refuse("no chapter would be left") }
        if !ChapterList.problems(target, soundDuration: sound).isEmpty { return refuse("the chapters cannot be put in order") }

        var quickTime: QuickTimeWrite?
        if let track, let qt, !ChapterList.same(qt, target) {
            if target[0].start != 0 { return refuse("the first chapter does not start at the beginning") }
            let ticks = target.map { Int(($0.start * Double(track.timescale)).rounded()) }
            let end = Int((sound * Double(track.timescale)).rounded())
            if zip(ticks, ticks.dropFirst() + [end]).contains(where: { $0 >= $1 }) {
                return refuse("the chapters are too close together for the chapter track")
            }
            quickTime = QuickTimeWrite(position: track.position, keep: kept(target, from: track, titles: qt.map(\.title)))
        }
        var nero: Data?
        if let neroList, !ChapterList.same(neroList.chapters, target) {
            guard let box = NeroList.box(target, header: neroList.header) else {
                return refuse("there are too many chapters for the Nero list")
            }
            nero = box
        }
        guard quickTime != nil || nero != nil else { return nil }
        return Plan(target: target, faults: faults, hadQuickTime: track != nil, hadNero: neroList != nil,
                    quickTime: quickTime, nero: nero, original: audio)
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
        let f = MappedFile(data: moov)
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

    private static func quickTimeChanges(_ write: QuickTimeWrite, plan: Plan, moov: Box, in f: MappedFile,
                                         appendAt: Int) throws -> ([MoovEdit.Change], Data?) {
        guard let track = try ChapterTrack.find(in: f, moov: moov, fileSize: appendAt), track.position == write.position,
              let mdia = try Boxes.child("mdia", of: track.trak, in: f),
              let minf = try Boxes.child("minf", of: mdia, in: f),
              let mvhd = try Boxes.child("mvhd", of: moov, in: f) else { throw MP4Error.malformed("chapter track") }
        let sound = plan.original.soundDuration
        let ts = Double(track.timescale)
        let ticks = plan.target.map { Int(($0.start * ts).rounded()) }
        let end = Int((sound * ts).rounded())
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
            for c in plan.target {
                var text = Data(c.title.utf8)
                if text.count > 0xFFFF - encd.count { text = Data(text.prefix(0xFFFF - encd.count)) }
                var sample = Data(MoovEdit.be(UInt16(text.count)))
                sample.append(text)
                sample.append(encd)
                offsets.append(appendAt + 8 + body.count)
                sizes.append(sample.count)
                body.append(sample)
            }
            descriptions = Array(repeating: 1, count: plan.target.count)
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
        let durations: [(box: Box, at: (Bool) -> Int, value: Int)] = [
            (track.tkhd, { $0 ? 28 : 20 }, Int((sound * Double(movieScale)).rounded())),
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
        return (changes, appended)
    }

    /// Appends an `mdat` holding `samples` to the end of `file`.
    static func append(samples: Data, to file: URL) throws {
        guard samples.count <= Int(UInt32.max) - 8 else { throw MP4Error.malformed("chapter samples") }
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: MoovEdit.box("mdat", samples))
        try handle.close()
    }

    // MARK: Verifying

    /// Each list the copy has reads back as the target, no list was added or lost, and the
    /// quick check finds no chapter fault.
    static func check(_ copy: URL, plan: Plan) throws {
        let audio = try MP4Audio(copy)
        let f = try MappedFile(copy)
        let qt = try ChapterList.quickTime(f, audio)
        let nero = try ChapterList.nero(f, audio)
        guard (qt != nil) == plan.hadQuickTime, (nero != nil) == plan.hadNero else {
            throw SilenceMend.VerifyError("a chapter list was added or lost")
        }
        for list in [qt, nero].compactMap({ $0 }) where !ChapterList.same(list, plan.target) {
            throw SilenceMend.VerifyError("the chapters do not read back as written")
        }
        let faults = try QuickCheck.findings(for: copy).map(\.fault)
        if faults.contains(.chaptersBroken) || faults.contains(.chaptersDisagree) {
            throw SilenceMend.VerifyError("the chapters are still faulty")
        }
    }
}
