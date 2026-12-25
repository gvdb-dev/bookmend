import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

private func tempURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-\(UUID().uuidString)-\(name)")
}

private func aac(seconds: Double = 30, channels: Int = 2) throws -> URL {
    let url = tempURL("quick.m4a")
    try Fixtures.makeAAC(at: url, seconds: seconds, channels: channels)
    return url
}

private func faults(_ url: URL) throws -> [Fault] {
    try QuickCheck.findings(for: url).map(\.fault)
}

private func topTypes(_ url: URL) throws -> [String] {
    let f = try ByteReader(url)
    return try Boxes.children(of: 0..<f.count, in: f).map(\.type)
}

/// Every packet of `after` holds the bytes of the same packet of `before`.
private func soundIsUntouched(_ before: URL, _ after: URL) throws -> Bool {
    let a = try MP4Audio(before), b = try MP4Audio(after)
    guard a.packets.sizes == b.packets.sizes, a.packets.times == b.packets.times else { return false }
    let fa = try ByteReader(before), fb = try ByteReader(after)
    for i in 0..<a.packets.sizes.count {
        let x = a.packets.offsets[i]..<(a.packets.offsets[i] + a.packets.sizes[i])
        let y = b.packets.offsets[i]..<(b.packets.offsets[i] + b.packets.sizes[i])
        if try fa.bytes(x) != fb.bytes(y) { return false }
    }
    return true
}

@Test func aCleanFileHasNoQuickFindings() throws {
    let url = try aac()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    #expect(try QuickCheck.findings(for: url).isEmpty)
}

@Test func indexAtEndIsFound() throws {
    let url = try aac()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.moveIndexToEnd(url)
    #expect(try faults(url) == [.indexAtEnd])
    #expect(try MP4Audio(url).packets.sizes.count > 1000)
}

@Test func indexIsMovedAndSoundUntouched() throws {
    let url = try aac()
    let original = tempURL("original.m4a")
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: original); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.moveIndexToEnd(url)
    try FileManager.default.copyItem(at: url, to: original)
    let shaBefore = try SafeUpdate.sha256(of: url)

    let outcome = try Mender.mend(url, only: [.index])
    #expect(outcome.mended == [.indexAtEnd])
    #expect(outcome.refused.isEmpty)
    let top = try topTypes(url)
    #expect(top.first == "ftyp" && top.dropFirst().first == "moov" && top.last == "mdat")
    #expect(try soundIsUntouched(original, url))
    #expect(try faults(url).isEmpty)
    let listen = try ListenThrough.findings(for: url)
    #expect(listen.listened && listen.findings.isEmpty && listen.damagedPackets.isEmpty)

    let undo = try #require(outcome.undo)
    let layout = try #require(undo.originalLayout)
    #expect(layout.map(\.type) == (try topTypes(original)))
    #expect(layout.filter { $0.type == "mdat" }.allSatisfy { $0.stored == nil })
    #expect(undo.soundChanges.isEmpty)
    try Undo.revert(url, with: undo)
    #expect(try SafeUpdate.sha256(of: url) == shaBefore)
}

@Test func anIndexAlreadyInFrontIsLeftAlone() throws {
    let url = try aac()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let before = try SafeUpdate.sha256(of: url)
    let outcome = try Mender.mend(url, only: [.index, .length])
    #expect(outcome.mended.isEmpty && outcome.refused.isEmpty && outcome.undo == nil)
    #expect(try SafeUpdate.sha256(of: url) == before)
}

@Test func dryRunOfIndexAndLengthChangesNothing() throws {
    let url = try aac()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.moveIndexToEnd(url)
    try Fixtures.setMovieDuration(url, seconds: 3600)
    let before = try SafeUpdate.sha256(of: url)
    let outcome = try Mender.mend(url, only: [.index, .length], dryRun: true)
    #expect(Set(outcome.mended) == [.indexAtEnd, .wrongLength])
    #expect(outcome.undo == nil)
    #expect(try SafeUpdate.sha256(of: url) == before)
}

@Test func wrongLengthIsFound() throws {
    let url = try aac()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.setMovieDuration(url, seconds: 3600)
    let found = try QuickCheck.findings(for: url)
    #expect(found.map(\.fault) == [.wrongLength])
    let detail = try #require(found.first?.detail)
    #expect(detail.contains("1:00:00") && detail.contains("0:00:30"))
}

@Test func lengthIsMended() throws {
    let url = try aac()
    let original = tempURL("original.m4a")
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: original); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.setMovieDuration(url, seconds: 3600, media: true)
    try FileManager.default.copyItem(at: url, to: original)
    let shaBefore = try SafeUpdate.sha256(of: url)

    let outcome = try Mender.mend(url, only: [.length])
    #expect(outcome.mended == [.wrongLength])
    let mp4 = try MP4Audio(url)
    #expect(abs(mp4.movieDuration - mp4.soundDuration) < 1)
    #expect(abs(mp4.trackDuration - mp4.soundDuration) < 1)
    #expect(try faults(url).isEmpty)
    #expect(try soundIsUntouched(original, url))
    #expect(try topTypes(url) == (try topTypes(original)))
    let undo = try #require(outcome.undo)
    #expect(undo.soundChanges.isEmpty)
    try Undo.revert(url, with: undo)
    #expect(try SafeUpdate.sha256(of: url) == shaBefore)
}

@Test func indexAndLengthTogetherUndoInOneStep() throws {
    let url = try aac()
    let original = tempURL("original.m4a")
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: original); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.moveIndexToEnd(url)
    try Fixtures.setMovieDuration(url, seconds: 3600, media: true)
    try FileManager.default.copyItem(at: url, to: original)
    let shaBefore = try SafeUpdate.sha256(of: url)

    let outcome = try Mender.mend(url, only: [.index, .length])
    #expect(Set(outcome.mended) == [.indexAtEnd, .wrongLength])
    #expect(try faults(url).isEmpty)
    #expect(try soundIsUntouched(original, url))
    try Undo.revert(url, with: try #require(outcome.undo))
    #expect(try SafeUpdate.sha256(of: url) == shaBefore)
}

@Test func silenceIndexAndLengthShareOneUndoRecord() throws {
    let url = try aac()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.corrupt(url, packets: 200..<210)
    try Fixtures.moveIndexToEnd(url)
    try Fixtures.setMovieDuration(url, seconds: 3600)
    let shaBefore = try SafeUpdate.sha256(of: url)
    let outcome = try Mender.mend(url, only: [.silence, .index, .length])
    #expect(Set(outcome.mended) == [.soundDamaged, .indexAtEnd, .wrongLength])
    #expect(try faults(url).isEmpty)
    try Undo.revert(url, with: try #require(outcome.undo))
    #expect(try SafeUpdate.sha256(of: url) == shaBefore)
}

@Test func aFailedCheckAfterTheChangeLeavesTheFileAlone() throws {
    let url = try aac()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.moveIndexToEnd(url)
    let before = try SafeUpdate.sha256(of: url)
    #expect(throws: SilenceMend.VerifyError.self) {
        try Mender.mend(url, only: [.index], dryRun: false, listen: nil, afterChange: { copy in
            let h = try FileHandle(forUpdating: copy)
            defer { try? h.close() }
            let table = try MP4Audio(copy).packets
            try h.seek(toOffset: UInt64(table.offsets[10]))
            try h.write(contentsOf: Data([0xAA, 0xBB]))
        })
    }
    #expect(try SafeUpdate.sha256(of: url) == before)
}

@Test func fragmentedIsNotHandled() throws {
    let src = try aac()
    let url = tempURL("fragmented.m4a")
    defer { try? FileManager.default.removeItem(at: src); try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try MP4Surgery.appendMoof(from: src, to: url)
    let found = try QuickCheck.findings(for: url)
    #expect(found.map(\.fault) == [.notHandled])
    let before = try SafeUpdate.sha256(of: url)
    let outcome = try Mender.mend(url, only: [.index, .length])
    #expect(outcome.mended.isEmpty)
    #expect(outcome.refused.count == 1 && outcome.refused[0].0 == .notHandled)
    #expect(outcome.refused[0].1 == found[0].detail)
    #expect(try SafeUpdate.sha256(of: url) == before)
}

@Test func moreThanTwoChannelsIsNotHandled() throws {
    let url = tempURL("surround.m4a")
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.makeAAC(at: url, seconds: 2)
    try Fixtures.setChannelCount(url, channels: 6)
    try Fixtures.moveIndexToEnd(url)
    #expect(try faults(url) == [.notHandled])
    let outcome = try Mender.mend(url, only: [.index])
    #expect(outcome.mended.isEmpty && outcome.refused.first?.0 == .notHandled)
}

@Test func mp3AndOtherFilesAreHandledAsRuled() throws {
    let mp3 = tempURL("a.mp3")
    defer { try? FileManager.default.removeItem(at: mp3) }
    try Fixtures.makeMP3(frames: 50).write(to: mp3)
    #expect(try QuickCheck.findings(for: mp3).isEmpty)
    // The index mend does not apply to an MP3, and this one states no length: skipped, not refused.
    let outcome = try Mender.mend(mp3, only: [.index, .length])
    #expect(outcome.mended.isEmpty)
    #expect(outcome.refused.isEmpty)
    let all = try Mender.mend(mp3)
    #expect(all.mended.isEmpty)
    #expect(all.refused.isEmpty)
    let other = tempURL("a.wav")
    defer { try? FileManager.default.removeItem(at: other) }
    try Data(count: 64).write(to: other)
    #expect(throws: MP4Error.notMP4) { try QuickCheck.findings(for: other) }
    #expect(throws: MP4Error.notMP4) { try Mender.mend(other, only: [.index]) }
}

// MARK: MovieWriter

private func biggerMoov(_ url: URL, by extra: Int) throws -> Data {
    let mp4 = try MP4Audio(url)
    var moov = try ByteReader(url).bytes(mp4.moov.start..<(mp4.moov.start + mp4.moov.size))
    var udta = Data()
    udta.append(contentsOf: withUnsafeBytes(of: UInt32(extra).bigEndian, Array.init))
    udta.append(contentsOf: Array("free".utf8))
    udta.append(Data(repeating: 7, count: extra - 8))
    moov.append(udta)
    moov.replaceSubrange(0..<4, with: withUnsafeBytes(of: UInt32(moov.count).bigEndian, Array.init))
    return moov
}

@Test func aLargerIndexInFrontShiftsEveryChunkOffset() throws {
    let url = try aac()
    let original = tempURL("original.m4a")
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: original); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.moveIndexToEnd(url)
    try FileManager.default.copyItem(at: url, to: original)
    let moov = try biggerMoov(url, by: 100_000)
    try MovieWriter.write(moov: moov, into: url, placement: .front)
    #expect(try topTypes(url).prefix(2).elementsEqual(["ftyp", "moov"]))
    #expect(try soundIsUntouched(original, url))
}

/// Writes `moov` where the index is, and checks the sound and that the returned layout undoes it.
private func writeAndUndo(_ url: URL, original: URL, moov: Data) throws {
    let before = try SafeUpdate.sha256(of: url)
    let size = try ByteReader(url).count
    let layout = try MovieWriter.write(moov: moov, into: url, placement: .whereItIs)
    #expect(try soundIsUntouched(original, url))
    #expect(try MP4Audio(url).moov.size == moov.count)
    #expect(layout.count == (try topTypes(url)).count)
    let record = UndoRecord(fileName: url.lastPathComponent, sha256Before: before,
                            sha256After: try SafeUpdate.sha256(of: url), originalLayout: layout)
    try Undo.revert(url, with: record)
    #expect(try SafeUpdate.sha256(of: url) == before)
    #expect(try ByteReader(url).count == size)
    try MovieWriter.write(moov: moov, into: url, placement: .whereItIs)
}

@Test func aLargerIndexWhereItIsUsesTheFollowingFreeBox() throws {
    let url = try aac()
    let original = tempURL("original.m4a")
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: original); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try FileManager.default.copyItem(at: url, to: original)
    #expect(try topTypes(url) == ["ftyp", "moov", "free", "mdat"])
    let size = try ByteReader(url).count
    try writeAndUndo(url, original: original, moov: try biggerMoov(url, by: 64))
    #expect(try ByteReader(url).count == size)
    #expect(try topTypes(url) == ["ftyp", "moov", "free", "mdat"])
}

@Test func aLargerIndexThanTheFreeBoxRewritesTheFile() throws {
    let url = try aac()
    let original = tempURL("original.m4a")
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: original); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try FileManager.default.copyItem(at: url, to: original)
    let size = try ByteReader(url).count
    try writeAndUndo(url, original: original, moov: try biggerMoov(url, by: 500_000))
    #expect(try ByteReader(url).count == size + 500_000)
}

@Test func aSmallerIndexGivesBytesToTheFreeBox() throws {
    let url = try aac()
    let original = tempURL("original.m4a")
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: original); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try FileManager.default.copyItem(at: url, to: original)
    let o = try MP4Audio(original).moov
    let smaller = try ByteReader(original).bytes(o.start..<(o.start + o.size))
    try MovieWriter.write(moov: try biggerMoov(url, by: 200), into: url, placement: .whereItIs)
    try writeAndUndo(url, original: original, moov: smaller)
}

@Test func anOffsetPastFourGigabytesIsRefused() throws {
    let url = try aac()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    var moov = try ByteReader(url).bytes({ let m = try! MP4Audio(url).moov; return m.start..<(m.start + m.size) }())
    #expect(throws: MP4Error.malformed("stco overflow")) {
        try MovieWriter.shiftChunkOffsets(in: &moov) { $0 + 0xFFFF_FFFF }
    }
}

// MARK: One update, and every track

private func chunkBytes(_ url: URL) throws -> [[Data]] {
    let f = try ByteReader(url)
    let moov = try MP4Audio(url).moov
    return try MovieWriter.chunks(in: f, moov: moov).filter { !$0.isAudio }.map { track in
        try track.chunks.map { try f.bytes($0.start..<($0.start + min(16, $0.length))) }
    }
}

@Test func everyTracksChunksStillPointAtTheSameBytes() throws {
    let url = try aac()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.addTextTrack(url)
    try Fixtures.moveIndexToEnd(url)
    let before = try chunkBytes(url)
    #expect(before.count == 1 && before[0].count > 3)
    #expect(before[0].allSatisfy { Fixtures.textTrackBytes.range(of: $0) != nil })
    let outcome = try Mender.mend(url, only: [.index])
    #expect(outcome.mended == [.indexAtEnd])
    #expect(try chunkBytes(url) == before)
    #expect(try topTypes(url).prefix(2).elementsEqual(["ftyp", "moov"]))
    try Undo.revert(url, with: try #require(outcome.undo))
    #expect(try chunkBytes(url) == before)
}

@Test func aVerifyFailureInASilenceAndIndexCallLeavesNothingChanged() throws {
    let folder = tempURL("folder")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("book.m4a")
    try Fixtures.makeAAC(at: url, seconds: 30)
    try Fixtures.corrupt(url, packets: 200..<210)
    try Fixtures.moveIndexToEnd(url)
    let before = try Data(contentsOf: url)
    var runs = 0
    #expect(throws: SilenceMend.VerifyError.self) {
        try Mender.mend(url, only: [.silence, .index], dryRun: false, listen: nil, afterChange: { copy in
            runs += 1
            let h = try FileHandle(forUpdating: copy)
            defer { try? h.close() }
            let table = try MP4Audio(copy).packets
            try h.seek(toOffset: UInt64(table.offsets[500]))
            try h.write(contentsOf: Data([0xAA, 0xBB]))
        })
    }
    #expect(runs == 1)
    #expect(try Data(contentsOf: url) == before)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["book.m4a"])
}

@Test func silenceAndIndexInOneCallReadTheSilenceAtTheNewOffsets() throws {
    let url = try aac()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.corrupt(url, packets: 200..<210)
    try Fixtures.moveIndexToEnd(url)
    let outcome = try Mender.mend(url, only: [.silence, .index])
    #expect(Set(outcome.mended) == [.soundDamaged, .indexAtEnd])
    let listen = try ListenThrough.findings(for: url)
    #expect(listen.listened && listen.damagedPackets.isEmpty)
    #expect(try topTypes(url).prefix(2).elementsEqual(["ftyp", "moov"]))
}

@Test func aLengthTooLongForTheFileIsRefusedNotThrown() throws {
    let url = try aac()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.moveIndexToEnd(url)
    // A huge movie timescale: 30 s no longer fits the 32 bit duration.
    let f = try ByteReader(url)
    let mvhd = try #require(try Boxes.find(["moov", "mvhd"], in: f))
    let h = try FileHandle(forUpdating: url)
    try h.seek(toOffset: UInt64(mvhd.body.lowerBound + 12))
    try h.write(contentsOf: Data([0x0F, 0xFF, 0xFF, 0xFF, 0, 0, 0, 1]))
    try h.close()
    let outcome = try Mender.mend(url, only: [.index, .length])
    #expect(outcome.mended == [.indexAtEnd])
    #expect(outcome.refused.count == 1 && outcome.refused[0].0 == .wrongLength)
    #expect(try topTypes(url).prefix(2).elementsEqual(["ftyp", "moov"]))
}

// MARK: Crafted files

@Test func aStatedLengthTooLongToCountIsAWrongLength() throws {
    let url = try aac(seconds: 3)
    defer { try? FileManager.default.removeItem(at: url) }
    try Fixtures.moveIndexToEnd(url)
    try Fixtures.setWideMovieHeader(url, timescale: 1, duration: .max)
    let found = try QuickCheck.findings(for: url)
    let wrong = try #require(found.first { $0.fault == .wrongLength })
    #expect(wrong.detail == "says ?:??:??, sound is 0:00:03")
}

@Test func aClockOfTimesThatCannotBeCountedIsUnknown() {
    #expect(Finding.clock(3725.9) == "1:02:05")
    #expect(Finding.clock(-4) == "0:00:00")
    for t in [Double.infinity, -.infinity, .nan, 1.8e19, Double(Int.max)] { #expect(Finding.clock(t) == "?:??:??", "\(t)") }
}
