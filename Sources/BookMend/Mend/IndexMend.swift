import Foundation

/// Moves the index to the front and corrects the stated length. The sound is never changed:
/// only the `moov` box, and the offsets in it, are. Planning, applying and checking are
/// separate, so `Mender` can put every mend of a call into one working copy.
enum IndexMend {
    private static let notMP4 = "not an MP4 file"
    private static let tooLarge = "the file is too large to move the index"
    /// Bytes compared at the start of each chunk of every track.
    private static let chunkHead = 16

    struct Plan {
        let fixIndex: Bool
        let fixLength: Bool
        /// The whole `moov` box to write, with offsets as they are in the file now.
        let moov: Data
        let original: MP4Audio

        var faults: [Fault] { (fixIndex ? [.indexAtEnd] : []) + (fixLength ? [.wrongLength] : []) }
    }

    /// Looks at the file and decides what to do, or refuses. Changes nothing.
    static func prepare(_ url: URL, index wantIndex: Bool, length wantLength: Bool,
                        into outcome: inout MendOutcome) throws -> Plan? {
        let asked: [Fault] = (wantIndex ? [.indexAtEnd] : []) + (wantLength ? [.wrongLength] : [])
        switch url.pathExtension.lowercased() {
        case "m4b", "m4a":
            break
        case "mp3":
            for fault in asked { outcome.refused.append((fault, notMP4)) }
            return nil
        default:
            throw MP4Error.notMP4
        }

        let found = try QuickCheck.findings(for: url)
        if let stop = found.first(where: { $0.fault == .notHandled }) {
            outcome.refused.append((.notHandled, stop.detail ?? stop.sentence))
            return nil
        }
        let fixIndex = wantIndex && found.contains { $0.fault == .indexAtEnd }
        var fixLength = wantLength && found.contains { $0.fault == .wrongLength }
        guard fixIndex || fixLength else { return nil }

        let original = try MP4Audio(url)
        var moov: Data?
        if fixLength {
            do {
                moov = try MovieWriter.movieBox(original, settingDurationsTo: original.soundDuration)
            } catch MP4Error.malformed("duration overflow") {
                outcome.refused.append((.wrongLength, "the length is too long to be stored in this file"))
                fixLength = false
            }
        }
        guard fixIndex || fixLength else { return nil }
        let box = try moov ?? MappedFile(url).bytes(original.moov.start..<(original.moov.start + original.moov.size))
        return Plan(fixIndex: fixIndex, fixLength: fixLength, moov: box, original: original)
    }

    /// Writes `moov` (the plan's, or one with more changes made to it) into the working copy, in
    /// front when `fixIndex`. Returns the original layout for the undo record, and whether the
    /// index could not be moved because an offset would pass 2^32: the `moov` is then still
    /// written where it is when `mustWrite` (other changes are in it), and a refusal is added
    /// to `outcome`.
    static func apply(moov: Data, fixIndex: Bool, mustWrite: Bool, to copy: URL, into outcome: inout MendOutcome) throws
        -> (layout: [UndoBox]?, indexRefused: Bool) {
        if fixIndex {
            do {
                return (try MovieWriter.write(moov: moov, into: copy, placement: .front), false)
            } catch MP4Error.malformed("stco overflow") {
                outcome.refused.append((.indexAtEnd, tooLarge))
                guard mustWrite else { return (nil, true) }
            }
            return (try MovieWriter.write(moov: moov, into: copy, placement: .whereItIs), true)
        }
        return (try MovieWriter.write(moov: moov, into: copy, placement: .whereItIs), false)
    }

    /// The copy must hold the same sound at the same times (silence where `silence` replaced
    /// it), the same bytes at the start of every chunk of every other track, and no longer show
    /// the faults that were mended. `changedTrack` is a track whose chunks a chapter mend changed.
    static func check(_ copy: URL, plan: Plan, indexMoved: Bool, source: URL, silence: SilenceMend.Plan?,
                      changedTrack: Int? = nil) throws {
        try checkSound(copy, original: plan.original, source: source, silence: silence, changedTrack: changedTrack)
        let faults = try QuickCheck.findings(for: copy).map(\.fault)
        if indexMoved, faults.contains(.indexAtEnd) { throw SilenceMend.VerifyError("the index is still at the end") }
        if plan.fixLength, faults.contains(.wrongLength) { throw SilenceMend.VerifyError("the stated length is still wrong") }
        if faults.contains(.notHandled) { throw SilenceMend.VerifyError("the mended copy is not handled") }
    }

    /// Every packet of the copy holds the bytes it held in `source` (or its silence), at the same
    /// time, and every chunk of every track but the audio and `changedTrack` points at the same
    /// bytes as before.
    static func checkSound(_ copy: URL, original: MP4Audio, source: URL, silence: SilenceMend.Plan?,
                           changedTrack: Int?) throws {
        let after = try MP4Audio(copy)
        let a = original.packets, b = after.packets
        guard a.sizes == b.sizes, a.times == b.times, a.descriptionIndices == b.descriptionIndices,
              after.config == original.config, after.sampleEntryCount == original.sampleEntryCount
        else { throw SilenceMend.VerifyError("the packets changed") }
        var silent: [Int: Data] = [:]
        if let silence {
            for (k, i) in silence.replaced.enumerated() { silent[i] = silence.edits[k].replacement }
        }
        let was = try MappedFile(source), now = try MappedFile(copy)
        for i in 0..<a.sizes.count {
            let x = a.offsets[i]..<(a.offsets[i] + a.sizes[i])
            let y = b.offsets[i]..<(b.offsets[i] + b.sizes[i])
            guard try (silent[i] ?? was.bytes(x)) == now.bytes(y) else { throw SilenceMend.VerifyError("packet \(i) changed") }
        }
        // Every other track (chapters, cover) must still point at the same bytes.
        let oldChunks = try MovieWriter.chunks(in: was, moov: original.moov)
        let newChunks = try MovieWriter.chunks(in: now, moov: after.moov)
        guard oldChunks.count == newChunks.count, oldChunks.map(\.isAudio) == newChunks.map(\.isAudio) else {
            throw SilenceMend.VerifyError("the chunks changed")
        }
        for (t, track) in oldChunks.enumerated() where !track.isAudio && t != changedTrack {
            guard track.chunks.count == newChunks[t].chunks.count else { throw SilenceMend.VerifyError("the chunks changed") }
            for (c, chunk) in track.chunks.enumerated() {
                let n = min(chunkHead, chunk.length, was.count - chunk.start)
                let moved = newChunks[t].chunks[c]
                guard n >= 0, moved.length == chunk.length, moved.start <= now.count - n,
                      try was.bytes(chunk.start..<(chunk.start + n)) == now.bytes(moved.start..<(moved.start + n))
                else { throw SilenceMend.VerifyError("chunk \(c) of track \(t) points at other bytes") }
            }
        }
    }
}
