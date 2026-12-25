import Foundation

public enum Mend: String, Codable, Sendable, CaseIterable {
    case silence, index, length, chapters, parts, reencode
}

public struct MendOutcome: Sendable {
    public var mended: [Fault]
    public var refused: [(Fault, String)]
    public var undo: UndoRecord?
    /// The original, kept beside the file after a re-encode; nil otherwise.
    public var kept: URL?
    /// Where `undo` was written, before the mended file took the original's place.
    public var undoFile: URL?
    /// True when an undo file from a mend that never finished was found and removed (with
    /// `dryRun`, found and left): the file was still as it was before that mend.
    public var removedUnfinishedUndo = false

    public init(mended: [Fault] = [], refused: [(Fault, String)] = [], undo: UndoRecord? = nil, kept: URL? = nil,
                undoFile: URL? = nil) {
        self.mended = mended
        self.refused = refused
        self.undo = undo
        self.kept = kept
        self.undoFile = undoFile
    }
}

/// The one entry point for changing a file's contents. Every mend goes through `SafeUpdate`.
public enum Mender {
    /// The undo record is written to `undoFile` (by default `Undo.fileURL(for: url)`), and
    /// flushed, before the mended file takes the original's place, and only once it has been
    /// shown to give the original back from the mended copy. While an undo file is at that name,
    /// a mend that would change the file is refused, unless it is from a mend that never
    /// finished (the file is still as it was before it): that one is removed, and the mend goes on.
    ///
    /// With `.reencode` in `only`, this blocks for the whole re-encode, as `Reencode.reencode`
    /// does: call it from a plain thread, not from an actor or the cooperative pool.
    ///
    /// With `.silence` in `only` and no `listen`, every packet is decoded first, as
    /// `ListenThrough.findings` does, also with `dryRun`: several seconds for a long book. Pass
    /// the listen result already made, or leave `.silence` out, to plan in a fraction of a second
    /// (longer for an MP3 whose length looks wrong, which is read through).
    public static func mend(
        _ url: URL,
        only: Set<Mend> = Set(Mend.allCases).subtracting([.reencode, .parts]),
        dryRun: Bool = false,
        listen: ListenResult? = nil,
        undoFile: URL? = nil
    ) throws -> MendOutcome {
        try mend(url, only: only, dryRun: dryRun, listen: listen, undoFile: undoFile, afterChange: nil, swap: nil)
    }

    static let earlierUndo = "an earlier mend can be undone first"

    /// As `mend`, with a hook that runs on the working copy after the changes are written and
    /// before they are verified, and the swap given. For tests of the fail-safe paths only.
    static func mend(
        _ url: URL, only: Set<Mend>, dryRun: Bool, listen: ListenResult?, undoFile: URL? = nil,
        afterChange: ((URL) throws -> Void)?, swap: ((URL, URL) -> Int32)? = nil
    ) throws -> MendOutcome {
        var outcome = MendOutcome()
        let undoFile = undoFile ?? Undo.fileURL(for: url)
        // An undo file from a mend that stopped before the swap describes a change never made.
        let unfinished = try Undo.isUnfinished(undoFile, for: url)
        if unfinished {
            if !dryRun { try Undo.removeUnfinished(undoFile) }
            outcome.removedUnfinishedUndo = true
        }
        if only.contains(.reencode), try reencodeMixed(url, dryRun: dryRun, into: &outcome) { return outcome }
        let silence = only.contains(.silence) ? try SilenceMend.prepare(url, listen: listen, into: &outcome) : nil
        let wantsMovie = only.contains(.index) || only.contains(.length)
        let movie = wantsMovie
            ? try IndexMend.prepare(url, index: only.contains(.index), length: only.contains(.length), into: &outcome)
            : nil
        let chapters = only.contains(.chapters) ? try ChapterMend.prepare(url, into: &outcome) : nil
        let mp3Length = only.contains(.length) ? try MP3LengthMend.prepare(url, into: &outcome) : nil
        if silence == nil && movie == nil && chapters == nil && mp3Length == nil { return outcome }
        if !unfinished, try FileCheck.exists(undoFile, link: true) {
            var planned: [Fault] = silence != nil ? [.soundDamaged] : []
            planned += (movie?.faults ?? []) + (mp3Length != nil ? [.wrongLength] : []) + (chapters?.faults ?? [])
            outcome.refused += planned.map { ($0, earlierUndo) }
            return outcome
        }
        if dryRun {
            if silence != nil { outcome.mended.append(.soundDamaged) }
            if let movie { outcome.mended += movie.faults }
            if mp3Length != nil { outcome.mended.append(.wrongLength) }
            if let chapters { outcome.mended += chapters.faults }
            return outcome
        }

        // Every selected mend goes into one working copy, one check and one undo record. The
        // chapter changes are made to the same `moov` as the length, then it is placed once.
        let name = url.lastPathComponent
        let before = try SafeUpdate.sha256(of: url)
        let size = try ByteReader(url).count
        var layout: [UndoBox]?
        var indexRefused = false
        var record: UndoRecord?
        do {
            try SafeUpdate.update(url, change: { copy in
                let edits = (silence?.edits ?? []) + (mp3Length.map { [$0.edit] } ?? [])
                if !edits.isEmpty { try SilenceMend.apply(edits, to: copy) }
                if movie != nil || chapters != nil {
                    var moov = try movie?.moov ?? Self.movieBox(of: copy)
                    var appended = false
                    var resized: ChapterMend.ResizedHeader?
                    let boxesBefore = try Self.topLevelCount(of: copy)
                    if let chapters {
                        let (changed, samples) = try ChapterMend.rewrite(moov, plan: chapters, appendAt: try ByteReader(copy).count)
                        moov = changed
                        if let samples {
                            resized = try ChapterMend.append(samples: samples, to: copy)
                            appended = true
                        }
                    }
                    (layout, indexRefused) = try IndexMend.apply(
                        moov: moov, fixIndex: movie?.fixIndex ?? false,
                        mustWrite: movie?.fixLength == true || chapters != nil, to: copy, into: &outcome)
                    // The appended chapter samples were not in the file before: undo leaves them
                    // out. The layout read from the copy must then be the original's and one more.
                    if appended, var l = layout {
                        guard l.count == boxesBefore + 1, l.last?.type == "mdat" else {
                            throw SilenceMend.VerifyError("the appended chapter titles are not a box of their own")
                        }
                        l.removeLast()
                        if let resized { l[resized.index].header = resized.header }
                        layout = l
                    }
                }
                if edits.isEmpty && layout == nil { throw NothingChanged() }
                try afterChange?(copy)
            }, verify: { copy in
                if let silence { try SilenceMend.check(copy, plan: silence, originalSize: size, relocated: layout != nil) }
                if let mp3Length { try MP3LengthMend.check(copy, plan: mp3Length) }
                if let movie {
                    try IndexMend.check(copy, plan: movie, indexMoved: movie.fixIndex && !indexRefused,
                                        source: url, silence: silence, changedTrack: chapters?.changedTrack)
                } else if let chapters {
                    try IndexMend.checkSound(copy, original: chapters.original, source: url, silence: silence,
                                             changedTrack: chapters.changedTrack)
                }
                if let chapters { try ChapterMend.check(copy, plan: chapters) }
                // The undo record is proven on the copy, then put on disk, before the swap.
                let made = UndoRecord(
                    fileName: name, sha256Before: before, sha256After: try SafeUpdate.sha256(of: copy),
                    originalLayout: layout,
                    soundChanges: ((mp3Length.map { [$0.edit] } ?? []) + (silence?.edits ?? []))
                        .map { SoundChange(offset: $0.offset, original: $0.original) })
                guard try Undo.restores(made, from: copy) else { throw UndoError.notProven }
                try Undo.write(made, to: undoFile)
                record = made
            }, clone: SafeUpdate.cloneFile, swap: swap ?? SafeUpdate.renameOver)
        } catch is NothingChanged {
            return outcome
        } catch {
            // The original is still at its name unless the swap was left part way: then the
            // record belongs to the new file, wherever it is, and is kept.
            if record != nil {
                if case SafeUpdateError.swapUncertain = error {} else { _ = unlink(undoFile.path) }
            }
            throw error
        }
        if silence != nil { outcome.mended.append(.soundDamaged) }
        if let movie {
            outcome.mended += movie.faults.filter { !($0 == .indexAtEnd && indexRefused) }
        }
        if mp3Length != nil { outcome.mended.append(.wrongLength) }
        if let chapters { outcome.mended += chapters.faults }
        outcome.undo = record
        outcome.undoFile = undoFile
        return outcome
    }

    static let afterReencode = "run the mend again after re-encoding"

    /// The re-encode, when it is selected and the parts are not all one format. It runs alone:
    /// the result is a fresh file, and any fault the quick check still finds in it is left for
    /// the next mend. Returns false when it has nothing to do, so the other mends run.
    private static func reencodeMixed(_ url: URL, dryRun: Bool, into outcome: inout MendOutcome) throws -> Bool {
        switch url.pathExtension.lowercased() {
        case "m4b", "m4a": break
        case "mp3":
            // One MP3 file is read as one format, so it is never mixed: nothing to re-encode,
            // and nothing to refuse. MP3 parts of a mixed book are refused by `reencodeParts`.
            return false
        default: throw MP4Error.notMP4
        }
        // A file that is not handled is refused by the other mends.
        if try QuickCheck.findings(for: url).contains(where: { $0.fault == .notHandled }) { return false }
        guard try MP4Audio(url).sampleEntryCount > 1 else { return false }
        if dryRun {
            outcome.mended.append(.mixedFormats)
            return true
        }
        do {
            outcome.kept = try Reencode.reencode(url, to: try Reencode.target(matching: url))
        } catch let refused as Reencode.Refused {
            outcome.refused.append((.mixedFormats, refused.reason))
            return true
        }
        outcome.mended.append(.mixedFormats)
        // The swap is done: a check that cannot run is reported, not thrown, so `kept` is.
        let found: [Finding]
        do {
            found = try QuickCheck.findings(for: url)
        } catch {
            outcome.refused.append((.notHandled, "the re-encoded file could not be checked (\(error)); " + afterReencode))
            return true
        }
        var left: [Fault] = []
        for finding in found where !left.contains(finding.fault) { left.append(finding.fault) }
        outcome.refused += left.map { ($0, afterReencode) }
        return true
    }

    /// What a chapter mend would write: the chosen list, cleaned. Nil when there is nothing to
    /// mend, the file has no chapter list, or the mend would be refused.
    public static func plannedChapters(for url: URL) throws -> [Chapter]? {
        var outcome = MendOutcome()
        return try ChapterMend.prepare(url, into: &outcome)?.target
    }

    private static func topLevelCount(of url: URL) throws -> Int {
        let f = try ByteReader(url)
        return try Boxes.children(of: 0..<f.count, in: f).count
    }

    /// The whole `moov` box of a file, as it is.
    private static func movieBox(of url: URL) throws -> Data {
        let f = try ByteReader(url)
        let moov = try MP4Audio(url, in: f).moov
        return try f.bytes(moov.start..<(moov.start + moov.size))
    }

    private struct NothingChanged: Error {}
}

/// Replaces damaged sound with silence of exactly the same size, so nothing moves.
enum SilenceMend {
    /// One replaced byte range: where it is, what it held, what goes there.
    struct Edit {
        let offset: Int
        let original: Data
        let replacement: Data
    }

    /// What to verify afterwards: the units (packets or frames) replaced, by index.
    struct Plan {
        var edits: [Edit]
        var replaced: [Int]
        var layout: Layout
    }

    /// The structure of the file that must be identical after the mend.
    enum Layout {
        case mp4(offsets: [Int], sizes: [Int], times: [Double], config: AACConfig)
        case mp3(offsets: [Int], sizes: [Int], times: [Double], sampleRate: Int, channels: Int)
    }

    private static let widen = 1.0
    /// Units decoded before a widened span, so priming and the bit reservoir are behind us.
    private static let lead = 12
    private static let notListened = "the sound could not be listened through"

    /// Decides what to replace, or refuses. Changes nothing.
    static func prepare(_ url: URL, listen: ListenResult?, into outcome: inout MendOutcome) throws -> Plan? {
        let ext = url.pathExtension.lowercased()
        guard ext == "m4b" || ext == "m4a" || ext == "mp3" else { return nil }
        let result = try listen ?? ListenThrough.findings(for: url)
        let isMP3 = ext == "mp3"
        let hasDamage = !result.damagedPackets.isEmpty

        // Only what the listen-through reported is changed. Bytes between MP3 frames that are
        // no tag BookMend knows (Lyrics3, a damaged header, anything else) are left as they are.
        guard hasDamage else { return nil }
        let plan: Plan?
        if isMP3 {
            if !result.listened {
                outcome.refused.append((.soundDamaged, notListened))
                return nil
            }
            plan = try planMP3(url, damaged: result.damagedPackets)
        } else {
            if !result.listened {
                outcome.refused.append((.soundDamaged, notListened))
                return nil
            }
            switch try planMP4(url, damaged: result.damagedPackets) {
            case .refused(let why):
                outcome.refused.append((.soundDamaged, why))
                return nil
            case .plan(let p):
                plan = p
            }
        }
        guard let plan, !plan.edits.isEmpty else { return nil }
        // Silence never changes a size: refuse before anything is written if one would.
        for edit in plan.edits where edit.replacement.count != edit.original.count {
            throw VerifyError("a replacement is not the size of what it replaces")
        }
        return plan
    }

    /// Writes the replacements into the working copy, at the offsets of the file before any mend.
    static func apply(_ edits: [Edit], to copy: URL) throws {
        let handle = try FileHandle(forUpdating: copy)
        defer { try? handle.close() }
        for edit in edits {
            try handle.seek(toOffset: UInt64(edit.offset))
            try handle.write(contentsOf: edit.replacement)
        }
        try handle.close()
    }

    // MARK: Planning

    private enum MP4Plan {
        case plan(Plan)
        case refused(String)
    }

    private static func planMP4(_ url: URL, damaged: [Int]) throws -> MP4Plan {
        let file = try ByteReader(url)
        let mp4 = try MP4Audio(url, in: file)
        guard let config = mp4.config else { return .refused("the sound is not AAC") }
        if config.objectType == 5 || config.objectType == 29 { return .refused("HE-AAC is not mended yet") }
        let table = mp4.packets
        var edits: [Edit] = []
        var replaced: [Int] = []
        for i in Set(damaged).sorted() {
            guard i >= 0, i < table.sizes.count else { throw MP4Error.malformed("packet \(i)") }
            if table.descriptionIndices[i] != 1 { return .refused("damage in a second sound format is not mended") }
            guard config.channels == 1 || config.channels == 2 else { return .refused("only mono and stereo are mended") }
            guard let silent = AACSilence.frame(channels: config.channels, size: table.sizes[i]) else {
                return .refused("packet \(i) is too small to hold silence")
            }
            let range = table.offsets[i]..<(table.offsets[i] + table.sizes[i])
            edits.append(Edit(offset: range.lowerBound, original: try file.bytes(range), replacement: silent))
            replaced.append(i)
        }
        return .plan(Plan(edits: edits, replaced: replaced,
                          layout: .mp4(offsets: table.offsets, sizes: table.sizes, times: table.times, config: config)))
    }

    private static func planMP3(_ url: URL, damaged: [Int]) throws -> Plan {
        let file = try ByteReader(url)
        let mp3 = try MP3Audio(file)
        let frames = mp3.frames
        var edits: [Edit] = []
        var replaced: [Int] = []
        let bad = Set(damaged).sorted()
        for i in bad where i < 0 || i >= frames.count { throw MP3Error.noFrames }
        // Walk the frames in order. A damaged frame is replaced, and so is every later frame
        // whose main_data_begin reaches back over main-data bytes of a replaced frame (it would
        // read from the silence). main_data_begin counts main-data bytes only, so going back
        // skips each earlier frame's header, CRC and side info.
        func mainDataSize(_ f: MP3Frame) -> Int { max(0, f.size - 4 - (f.hasCRC ? 2 : 0) - f.sideInfoSize) }
        var isReplaced = [Bool](repeating: false, count: frames.count)
        var next = 0
        for (index, f) in frames.enumerated() {
            var replace = false
            if next < bad.count, bad[next] == index {
                replace = true
                next += 1
            } else if f.mainDataBegin > 0 {
                var need = f.mainDataBegin
                var k = index - 1
                while need > 0, k >= 0 {
                    let size = mainDataSize(frames[k])
                    if size > 0 {
                        if isReplaced[k] { replace = true; break }
                        need -= size
                    }
                    k -= 1
                }
            }
            if replace {
                edits.append(Edit(offset: f.offset, original: try file.bytes(f.offset..<(f.offset + f.size)),
                                  replacement: MP3Silence.frame(like: f)))
                replaced.append(index)
                isReplaced[index] = true
            }
        }
        return Plan(edits: edits, replaced: replaced,
                    layout: .mp3(offsets: frames.map(\.offset), sizes: frames.map(\.size), times: frames.map(\.time),
                                 sampleRate: mp3.sampleRate, channels: mp3.channels))
    }

    // MARK: Verifying

    struct VerifyError: Error, CustomStringConvertible {
        let description: String
        init(_ d: String) { description = d }
    }

    /// `relocated` is true when the index was moved in the same update: sizes and times must
    /// still match, but offsets are the copy's own (the caller checks the bytes at them).
    static func check(_ copy: URL, plan: Plan, originalSize: Int, relocated: Bool = false) throws {
        let file = try ByteReader(copy)
        if !relocated {
            guard file.count == originalSize else { throw VerifyError("the mended copy changed size") }
            for edit in plan.edits {
                guard try file.bytes(edit.offset..<(edit.offset + edit.replacement.count)) == edit.replacement else {
                    throw VerifyError("the mended copy does not hold the silence")
                }
            }
        }
        switch plan.layout {
        case let .mp4(offsets, sizes, times, config):
            let table = try MP4Audio(copy, in: file).packets
            guard relocated || table.offsets == offsets, table.sizes == sizes, table.times == times else {
                throw VerifyError("the packets moved")
            }
            let at = relocated ? table.offsets : offsets
            if plan.replaced.isEmpty { return }
            let ranges = widened(plan.replaced, times: times)
            for range in ranges {
                let decoder = try PacketDecoder(aac: config)
                for i in max(0, range.lowerBound - lead)..<range.upperBound where table.descriptionIndices[i] == 1 {
                    let result = decoder.decode(try file.bytes(at[i]..<(at[i] + sizes[i])))
                    if case .damaged = result, i >= range.lowerBound {
                        throw VerifyError("the mended copy still fails to decode at packet \(i)")
                    }
                }
            }
        case let .mp3(offsets, sizes, times, sampleRate, channels):
            let audio = try MP3Audio(file)
            guard audio.frames.map(\.offset) == offsets, audio.frames.map(\.size) == sizes,
                  audio.frames.map(\.time) == times else { throw VerifyError("the frames moved") }
            if plan.replaced.isEmpty { return }
            for range in widened(plan.replaced, times: times) {
                let decoder = try PacketDecoder(mp3SampleRate: sampleRate, channels: channels)
                for i in max(0, range.lowerBound - lead)..<range.upperBound {
                    let result = decoder.decode(try file.bytes(offsets[i]..<(offsets[i] + sizes[i])))
                    if case .damaged = result, i >= range.lowerBound {
                        throw VerifyError("the mended copy still fails to decode at frame \(i)")
                    }
                }
            }
        }
    }

    /// Each run of replaced units widened by `widen` seconds each side, overlapping ranges joined.
    private static func widened(_ replaced: [Int], times: [Double]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        for i in replaced {
            let lo = firstIndex(atOrAfter: times[i] - widen, in: times)
            let hi = firstIndex(atOrAfter: times[i] + widen, in: times) + 1
            let r = lo..<min(times.count, max(hi, i + 1))
            if let last = ranges.last, r.lowerBound <= last.upperBound {
                ranges[ranges.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else {
                ranges.append(r)
            }
        }
        return ranges
    }

    private static func firstIndex(atOrAfter t: Double, in times: [Double]) -> Int {
        var lo = 0, hi = times.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if times[mid] < t { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}
