import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

private func tempURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-\(UUID().uuidString)-\(name)")
}

private func aac(seconds: Double = 30, corrupting ranges: [Range<Int>] = [], heAAC: Bool = false) throws -> URL {
    let url = tempURL("mend.m4a")
    try Fixtures.makeAAC(at: url, seconds: seconds, heAAC: heAAC)
    for r in ranges { try Fixtures.corrupt(url, packets: r) }
    return url
}

private func mp3(frames: Int = 100, mainDataBegin: [Int: Int] = [:], junkAfter: [Int: Int] = [:]) throws -> URL {
    let url = tempURL("mend.mp3")
    try Fixtures.makeMP3(frames: frames, mainDataBegin: mainDataBegin, junkAfter: junkAfter).write(to: url)
    return url
}

private func clean(_ url: URL) throws -> Bool {
    let r = try ListenThrough.findings(for: url)
    return r.listened && r.findings.isEmpty && r.damagedPackets.isEmpty
}

@Test func silencedFileDecodesCleanly() throws {
    let url = try aac(corrupting: [200..<210])
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let before = try Data(contentsOf: url)
    let table = try MP4Audio(url).packets
    #expect(try !clean(url))
    let outcome = try Mender.mend(url)
    #expect(outcome.mended == [.soundDamaged])
    #expect(outcome.refused.isEmpty)
    #expect(try clean(url))
    let after = try Data(contentsOf: url)
    #expect(after.count == before.count)
    var inside = Set<Int>()
    for i in 200..<210 { inside.formUnion(table.offsets[i]..<(table.offsets[i] + table.sizes[i])) }
    let differing = (0..<before.count).filter { before[$0] != after[$0] }
    #expect(!differing.isEmpty)
    #expect(differing.allSatisfy { inside.contains($0) })
    let tableAfter = try MP4Audio(url).packets
    #expect(tableAfter.times == table.times)
    #expect(tableAfter.offsets == table.offsets && tableAfter.sizes == table.sizes)
    let undo = try #require(outcome.undo)
    #expect(undo.fileName == url.lastPathComponent)
    #expect(undo.sha256After == (try SafeUpdate.sha256(of: url)))
    #expect(undo.originalLayout == nil)
}

@Test func undoGivesTheOriginalBack() throws {
    let url = try aac(corrupting: [200..<210])
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let before = try Data(contentsOf: url)
    let shaBefore = try SafeUpdate.sha256(of: url)
    let outcome = try Mender.mend(url)
    let undo = try #require(outcome.undo)
    #expect(undo.sha256Before == shaBefore)
    try Undo.revert(url, with: undo)
    #expect(try Data(contentsOf: url) == before)
}

@Test func firstAndLastPacket() throws {
    let url = tempURL("ends.m4a")
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.makeAAC(at: url, seconds: 10)
    let n = try MP4Audio(url).packets.sizes.count
    try Fixtures.corrupt(url, packets: 0..<2)
    try Fixtures.corrupt(url, packets: (n - 2)..<n)
    let outcome = try Mender.mend(url)
    #expect(outcome.mended == [.soundDamaged])
    #expect(try clean(url))
}

@Test func heAACIsRefused() throws {
    let url = try aac(seconds: 20, corrupting: [100..<105], heAAC: true)
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let before = try Data(contentsOf: url)
    let outcome = try Mender.mend(url)
    #expect(outcome.mended.isEmpty)
    #expect(outcome.undo == nil)
    #expect(outcome.refused.count == 1)
    #expect(outcome.refused.first?.0 == .soundDamaged)
    #expect(outcome.refused.first?.1 == "HE-AAC is not mended yet")
    #expect(try Data(contentsOf: url) == before)
}

@Test func mp3BadFrameAndItsReservoirFollower() throws {
    let url = try mp3(mainDataBegin: [51: 300])
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.corruptMP3(url, frames: 50..<51)
    let frames = try MP3Audio(url).frames
    let before = try Data(contentsOf: url)
    #expect(try !clean(url))
    let outcome = try Mender.mend(url)
    #expect(outcome.mended == [.soundDamaged])
    #expect(try clean(url))
    let after = try Data(contentsOf: url)
    #expect(after.count == before.count)
    for i in [50, 51] {
        let f = frames[i]
        #expect(after[f.offset + 4..<f.offset + f.size].allSatisfy { $0 == 0 })
    }
    // Frame 51's side info said main_data_begin 300; the replacement says 0.
    #expect(after[frames[51].offset + 4] == 0)
    let undo = try #require(outcome.undo)
    #expect(undo.soundChanges.map(\.offset) == [frames[50].offset, frames[51].offset])
    try Undo.revert(url, with: undo)
    #expect(try Data(contentsOf: url) == before)
}

/// A Lyrics3 v2 block, as some taggers put after the last frame (before an ID3v1 tag, if any).
private func lyrics3(_ text: String) -> Data {
    let fields = Data("IND00002".utf8) + Data("10".utf8) + Data("LYR".utf8)
        + Data(String(format: "%05d", text.utf8.count).utf8) + Data(text.utf8)
    let body = Data("LYRICSBEGIN".utf8) + fields
    return body + Data(String(format: "%06d", body.count).utf8) + Data("LYRICS200".utf8)
}

@Test func aCleanMP3WithALyrics3BlockIsLeftAlone() throws {
    let url = tempURL("lyrics.mp3")
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let data = Fixtures.makeMP3(frames: 200) + lyrics3("Some words that are not sound.")
    try data.write(to: url)
    #expect(try !MP3Audio(url).junk.isEmpty) // the parser does not know Lyrics3
    #expect(try clean(url))
    let dry = try Mender.mend(url, only: [.silence], dryRun: true)
    #expect(dry.mended.isEmpty && dry.refused.isEmpty)
    let outcome = try Mender.mend(url, only: [.silence])
    #expect(outcome.mended.isEmpty && outcome.refused.isEmpty)
    #expect(outcome.undo == nil)
    #expect(try Data(contentsOf: url) == data)
    #expect(!FileManager.default.fileExists(atPath: Undo.fileURL(for: url).path))
}

@Test func mendingDamagedFramesLeavesUnknownBytesAlone() throws {
    let url = tempURL("lyrics.mp3")
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    // Unknown bytes in the middle of the stream and a Lyrics3 block at its end.
    let block = lyrics3("Words.")
    try (Fixtures.makeMP3(frames: 120, junkAfter: [40: 300]) + block).write(to: url)
    var data = try Data(contentsOf: url)
    let middle = try #require(try MP3Audio(url).junk.first)
    data.replaceSubrange(middle, with: Data(repeating: 0x55, count: middle.count))
    try data.write(to: url)
    try Fixtures.corruptMP3(url, frames: 80..<81)
    let before = try Data(contentsOf: url)
    let frames = try MP3Audio(url).frames

    let outcome = try Mender.mend(url)
    #expect(outcome.mended == [.soundDamaged])
    #expect(try clean(url))
    let after = try Data(contentsOf: url)
    #expect(after[middle] == before[middle])
    #expect(after.suffix(block.count) == block)
    // Only the damaged frame's bytes changed, and only they are in the undo record.
    let f = frames[80]
    let differing = (0..<before.count).filter { before[$0] != after[$0] }
    #expect(!differing.isEmpty)
    #expect(differing.allSatisfy { (f.offset..<(f.offset + f.size)).contains($0) })
    let undo = try #require(outcome.undo)
    #expect(undo.soundChanges.map(\.offset) == [f.offset])
    try Undo.revert(url, with: undo)
    #expect(try Data(contentsOf: url) == before)
}

@Test func dryRunChangesNothing() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("dry.m4a")
    try Fixtures.makeAAC(at: url, seconds: 30)
    try Fixtures.corrupt(url, packets: 200..<210)
    let before = try Data(contentsOf: url)
    let outcome = try Mender.mend(url, dryRun: true)
    #expect(outcome.mended == [.soundDamaged])
    #expect(outcome.undo == nil)
    #expect(try Data(contentsOf: url) == before)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["dry.m4a"])
}

@Test func secondMendFindsNothing() throws {
    let url = try aac(corrupting: [200..<210])
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    _ = try Mender.mend(url)
    let once = try Data(contentsOf: url)
    let again = try Mender.mend(url)
    #expect(again.mended.isEmpty && again.refused.isEmpty)
    #expect(again.undo == nil)
    #expect(try Data(contentsOf: url) == once)
}

@Test func cleanFileIsUntouched() throws {
    let url = try aac(seconds: 5)
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let outcome = try Mender.mend(url)
    #expect(outcome.mended.isEmpty && outcome.undo == nil)
}

@Test func unlistenedDamageIsRefused() throws {
    let url = try aac(seconds: 10, corrupting: [100..<103])
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let before = try Data(contentsOf: url)
    var listen = try ListenThrough.findings(for: url)
    listen.listened = false
    let outcome = try Mender.mend(url, listen: listen)
    #expect(outcome.mended.isEmpty && outcome.undo == nil)
    #expect(outcome.refused.first?.1 == "the sound could not be listened through")
    #expect(try Data(contentsOf: url) == before)
}

@Test func outOfRangePacketIsRejectedAndTheFileIsLeftAlone() throws {
    // A damaged index outside the file throws, and the file is untouched.
    let url = try aac(seconds: 10, corrupting: [100..<103])
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let before = try Data(contentsOf: url)
    var listen = try ListenThrough.findings(for: url)
    listen.damagedPackets.append(Int.max)
    #expect(throws: (any Error).self) { try Mender.mend(url, listen: listen) }
    #expect(try Data(contentsOf: url) == before)
}

@Test func verifyRejectsACopyThatStillFailsToDecode() throws {
    let url = try aac(seconds: 10, corrupting: [100..<103])
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let mp4 = try MP4Audio(url)
    let t = mp4.packets
    let file = try ByteReader(url)
    // A "replacement" that is the damage itself: bytes match the plan, the decode must still fail.
    let edits = try (100..<103).map { i -> SilenceMend.Edit in
        let bytes = try file.bytes(t.offsets[i]..<(t.offsets[i] + t.sizes[i]))
        return SilenceMend.Edit(offset: t.offsets[i], original: bytes, replacement: bytes)
    }
    let plan = SilenceMend.Plan(edits: edits, replaced: [100, 101, 102],
                                layout: .mp4(offsets: t.offsets, sizes: t.sizes, times: t.times, config: try #require(mp4.config)))
    #expect(throws: SilenceMend.VerifyError.self) {
        try SilenceMend.check(url, plan: plan, originalSize: file.count)
    }
}

@Test func mp3ReservoirReachCountsMainDataBytesOnly() throws {
    // Frame 50 is damaged. 51 reaches back 10 bytes into 50: replaced. 52 reaches back 100 bytes,
    // into 51 only (51 is replaced by then): replaced. 54 reaches into 53 only: kept. 57 reaches
    // back 600 bytes over 56 and 55 (about 396 each), never 52: kept.
    let url = try mp3(mainDataBegin: [51: 10, 52: 100, 54: 5, 57: 600])
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.corruptMP3(url, frames: 50..<51)
    let frames = try MP3Audio(url).frames
    let original = try Data(contentsOf: url)
    let outcome = try Mender.mend(url)
    let changed = try #require(outcome.undo).soundChanges.map(\.offset)
    #expect(changed == [50, 51, 52].map { frames[$0].offset })
    #expect(try clean(url))
    #expect(try Data(contentsOf: url).count == original.count)
}

@Test func mp3ReachOverAKeptFrameIntoTheDamageIsReplaced() throws {
    // Frame 52 reaches back 500 main-data bytes: over all of frame 51 (kept) into frame 50's.
    let url = try mp3(mainDataBegin: [52: 500])
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.corruptMP3(url, frames: 50..<51)
    let frames = try MP3Audio(url).frames
    let changed = try #require(try Mender.mend(url).undo).soundChanges.map(\.offset)
    #expect(changed == [50, 52].map { frames[$0].offset })
}

@Test func secondFormatDamageIsRefused() throws {
    let url = try aac(seconds: 10, corrupting: [100..<103])
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.addSecondSampleEntry(url)
    try Fixtures.useSecondDescription(from: 1, url)
    let before = try Data(contentsOf: url)
    let listen = ListenResult(findings: [], completed: true, listened: true, damagedPackets: [100, 101, 102])
    let outcome = try Mender.mend(url, listen: listen)
    #expect(outcome.mended.isEmpty && outcome.undo == nil)
    #expect(outcome.refused.first?.1 == "damage in a second sound format is not mended")
    #expect(try Data(contentsOf: url) == before)
}

@Test func verifyFailureThroughMendLeavesTheFileAndNoHiddenFiles() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("fail.m4a")
    try Fixtures.makeAAC(at: url, seconds: 30)
    try Fixtures.corrupt(url, packets: 200..<205)
    let before = try Data(contentsOf: url)
    #expect(throws: (any Error).self) {
        try Mender.mend(url, only: [.silence], dryRun: false, listen: nil, afterChange: { copy in
            try Fixtures.corrupt(copy, packets: 202..<204)
        })
    }
    #expect(try Data(contentsOf: url) == before)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["fail.m4a"])
}

// MARK: The undo file is written, and proven, before the swap

private func undoFile(_ url: URL) -> URL { Undo.fileURL(for: url) }

private func removeAll(_ url: URL) {
    try? FileManager.default.removeItem(at: url)
    try? FileManager.default.removeItem(at: Undo.fileURL(for: url))
}

@Test func theUndoFileIsOnDiskBeforeTheSwap() throws {
    let url = try aac(corrupting: [200..<210])
    defer { removeAll(url) }
    var seenAtSwap: UndoRecord?
    let outcome = try Mender.mend(url, only: [.silence], dryRun: false, listen: nil, afterChange: nil, swap: { a, b in
        seenAtSwap = try? JSONDecoder().decode(UndoRecord.self, from: Data(contentsOf: undoFile(b)))
        return Darwin.rename(a.path, b.path) == 0 ? 0 : errno
    })
    #expect(outcome.mended == [.soundDamaged])
    #expect(seenAtSwap != nil)
    #expect(seenAtSwap == outcome.undo)
    #expect(outcome.undoFile == undoFile(url))
    let onDisk = try JSONDecoder().decode(UndoRecord.self, from: Data(contentsOf: undoFile(url)))
    #expect(onDisk == outcome.undo)
    #expect(onDisk.sha256After == (try SafeUpdate.sha256(of: url)))
}

@Test func aSwapThatFailsTakesTheUndoFileAway() throws {
    let url = try aac(corrupting: [200..<210])
    defer { removeAll(url) }
    let before = try Data(contentsOf: url)
    #expect(throws: SafeUpdateError.self) {
        try Mender.mend(url, only: [.silence], dryRun: false, listen: nil, afterChange: nil, swap: { _, _ in EIO })
    }
    #expect(try Data(contentsOf: url) == before)
    #expect(!FileManager.default.fileExists(atPath: undoFile(url).path))
}

@Test func aSwapLeftUncertainKeepsTheUndoFile() throws {
    let url = try aac(corrupting: [200..<210])
    defer { removeAll(url) }
    var copyPath: String?
    do {
        _ = try Mender.mend(url, only: [.silence], dryRun: false, listen: nil, afterChange: nil,
                            swap: { _, b in unlink(b.path); return EIO })
    } catch SafeUpdateError.swapUncertain(let path, _) {
        copyPath = path
    }
    let path = try #require(copyPath)
    defer { try? FileManager.default.removeItem(atPath: path) }
    let record = try JSONDecoder().decode(UndoRecord.self, from: Data(contentsOf: undoFile(url)))
    #expect(record.sha256After == (try SafeUpdate.sha256(of: URL(fileURLWithPath: path))))
}

@Test func aRecordThatCannotBeProvenRefusesTheMend() throws {
    // In a folder of its own, so another test's working files are not counted as leftovers.
    let made = try aac(corrupting: [200..<210])
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent(made.lastPathComponent)
    try FileManager.default.moveItem(at: made, to: url)
    let before = try Data(contentsOf: url)
    // A change no record covers, in a box no check reads: only the proof can see it.
    #expect(throws: UndoError.notProven) {
        try Mender.mend(url, only: [.silence], dryRun: false, listen: nil, afterChange: { copy in
            let h = try FileHandle(forUpdating: copy)
            defer { try? h.close() }
            try h.seek(toOffset: 9)
            try h.write(contentsOf: Data([0x5A]))
        })
    }
    #expect(try Data(contentsOf: url) == before)
    #expect(!FileManager.default.fileExists(atPath: undoFile(url).path))
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        .filter { $0.hasPrefix(".bookmend-") }
    #expect(leftovers.isEmpty)
}

@Test func anEarlierUndoFileRefusesAMendThatWouldChangeTheFile() throws {
    let url = try aac(corrupting: [200..<210])
    defer { removeAll(url) }
    try Data("{}".utf8).write(to: undoFile(url))
    let before = try Data(contentsOf: url)
    let outcome = try Mender.mend(url, only: [.silence])
    #expect(outcome.mended.isEmpty)
    #expect(outcome.refused.map(\.0) == [.soundDamaged])
    #expect(try Data(contentsOf: url) == before)
    #expect(try Data(contentsOf: undoFile(url)) == Data("{}".utf8))
}

/// A file left as a mend that stopped after its undo file was written and before the swap: the
/// original at its name, and an undo record whose sha256After matches nothing.
private func unfinishedMend() throws -> (url: URL, original: Data) {
    let url = try aac(corrupting: [200..<210])
    let original = try Data(contentsOf: url)
    _ = try Mender.mend(url, only: [.silence])
    try original.write(to: url)
    return (url, original)
}

@Test func anUndoFileFromAnUnfinishedMendIsRemovedAndTheMendGoesOn() throws {
    let (url, original) = try unfinishedMend()
    defer { removeAll(url) }
    let stale = try Data(contentsOf: undoFile(url))

    // A dry run changes nothing, the undo file included.
    let dry = try Mender.mend(url, only: [.silence], dryRun: true)
    #expect(dry.mended == [.soundDamaged])
    #expect(dry.refused.isEmpty)
    #expect(dry.removedUnfinishedUndo)
    #expect(try Data(contentsOf: undoFile(url)) == stale)
    #expect(try Data(contentsOf: url) == original)

    let outcome = try Mender.mend(url, only: [.silence])
    #expect(outcome.mended == [.soundDamaged])
    #expect(outcome.removedUnfinishedUndo)
    #expect(try clean(url))
    let record = try JSONDecoder().decode(UndoRecord.self, from: Data(contentsOf: undoFile(url)))
    #expect(record.sha256After == (try SafeUpdate.sha256(of: url)))
    try Undo.revert(url, with: record)
    #expect(try Data(contentsOf: url) == original)
}

@Test func revertingAnUnfinishedMendSaysSoAndChangesNothing() throws {
    let (url, original) = try unfinishedMend()
    defer { removeAll(url) }
    let record = try JSONDecoder().decode(UndoRecord.self, from: Data(contentsOf: undoFile(url)))
    #expect(throws: UndoError.mendNeverFinished) { try Undo.revert(url, with: record) }
    #expect(try Data(contentsOf: url) == original)
    #expect(try Undo.isUnfinished(undoFile(url), for: url))

    // A mended file, or one changed since, is not an unfinished mend.
    #expect(try Mender.mend(url, only: [.silence]).mended == [.soundDamaged])
    #expect(try !Undo.isUnfinished(undoFile(url), for: url))
}
