import Foundation

/// Moves the index to the front and corrects the stated length. The sound is never changed:
/// only the `moov` box, and the offsets in it, are.
enum IndexMend {
    private static let notMP4 = "not an MP4 file"

    static func run(_ url: URL, index wantIndex: Bool, length wantLength: Bool, dryRun: Bool,
                    afterChange: ((URL) throws -> Void)?, into outcome: inout MendOutcome) throws {
        let asked: [Fault] = (wantIndex ? [.indexAtEnd] : []) + (wantLength ? [.wrongLength] : [])
        switch url.pathExtension.lowercased() {
        case "m4b", "m4a":
            break
        case "mp3":
            for fault in asked { outcome.refused.append((fault, notMP4)) }
            return
        default:
            throw MP4Error.notMP4
        }

        let found = try QuickCheck.findings(for: url)
        if let stop = found.first(where: { $0.fault == .notHandled }) {
            outcome.refused.append((.notHandled, stop.detail ?? stop.sentence))
            return
        }
        let fixIndex = wantIndex && found.contains { $0.fault == .indexAtEnd }
        let fixLength = wantLength && found.contains { $0.fault == .wrongLength }
        let mended: [Fault] = (fixIndex ? [.indexAtEnd] : []) + (fixLength ? [.wrongLength] : [])
        guard !mended.isEmpty else { return }
        if dryRun {
            outcome.mended += mended
            return
        }

        let before = try SafeUpdate.sha256(of: url)
        let original = try MP4Audio(url)
        var layout: [UndoBox] = []
        var after = ""
        do {
            try SafeUpdate.update(url, change: { copy in
                let moov: Data
                if fixLength {
                    moov = try MovieWriter.movieBox(original, settingDurationsTo: original.soundDuration)
                } else {
                    moov = try MappedFile(url).bytes(original.moov.start..<(original.moov.start + original.moov.size))
                }
                layout = try MovieWriter.write(moov: moov, into: copy, placement: fixIndex ? .front : .whereItIs)
                try afterChange?(copy)
            }, verify: { copy in
                try check(copy, original: original, source: url, index: fixIndex, length: fixLength)
                after = try SafeUpdate.sha256(of: copy)
            })
        } catch MP4Error.malformed("stco overflow") {
            outcome.refused.append((fixIndex ? .indexAtEnd : .wrongLength, "the file is too large to move the index"))
            return
        }
        outcome.mended += mended
        let earlier = outcome.undo
        outcome.undo = UndoRecord(
            fileName: url.lastPathComponent, sha256Before: earlier?.sha256Before ?? before, sha256After: after,
            originalLayout: layout, soundChanges: earlier?.soundChanges ?? [])
    }

    /// The copy must hold the same sound at the same times, and no longer show the fault.
    private static func check(_ copy: URL, original: MP4Audio, source: URL, index: Bool, length: Bool) throws {
        let after = try MP4Audio(copy)
        let a = original.packets, b = after.packets
        guard a.sizes == b.sizes, a.times == b.times, a.descriptionIndices == b.descriptionIndices,
              after.config == original.config, after.sampleEntryCount == original.sampleEntryCount
        else { throw SilenceMend.VerifyError("the packets changed") }
        let was = try MappedFile(source), now = try MappedFile(copy)
        for i in 0..<a.sizes.count {
            let x = a.offsets[i]..<(a.offsets[i] + a.sizes[i])
            let y = b.offsets[i]..<(b.offsets[i] + b.sizes[i])
            guard try was.bytes(x) == now.bytes(y) else { throw SilenceMend.VerifyError("packet \(i) changed") }
        }
        let faults = try QuickCheck.findings(for: copy).map(\.fault)
        if index, faults.contains(.indexAtEnd) { throw SilenceMend.VerifyError("the index is still at the end") }
        if length, faults.contains(.wrongLength) { throw SilenceMend.VerifyError("the stated length is still wrong") }
        if faults.contains(.notHandled) { throw SilenceMend.VerifyError("the mended copy is not handled") }
    }
}
