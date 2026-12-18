import AVFoundation
import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

private func tempURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-\(UUID().uuidString)-\(name)")
}

private func book(seconds: Double = 30) throws -> URL {
    let url = tempURL("chapters.m4b")
    try Fixtures.makeAAC(at: url, seconds: seconds)
    return url
}

private func lists(_ url: URL) throws -> (quickTime: [Chapter]?, nero: [Chapter]?) {
    let audio = try MP4Audio(url)
    let f = try MappedFile(url)
    return (try ChapterList.quickTime(f, audio), try ChapterList.nero(f, audio))
}

private func chapters(_ list: [(Double, String)]) -> [Chapter] {
    list.map { Chapter(start: $0.0, title: $0.1) }
}

private func topTypes(_ url: URL) throws -> [String] {
    let f = try MappedFile(url)
    return try Boxes.children(of: 0..<f.count, in: f).map(\.type)
}

/// Every packet of `after` holds the bytes of the same packet of `before`.
private func soundIsUntouched(_ before: URL, _ after: URL) throws -> Bool {
    let a = try MP4Audio(before), b = try MP4Audio(after)
    guard a.packets.sizes == b.packets.sizes, a.packets.times == b.packets.times else { return false }
    let fa = try MappedFile(before), fb = try MappedFile(after)
    for i in 0..<a.packets.sizes.count {
        let x = a.packets.offsets[i]..<(a.packets.offsets[i] + a.packets.sizes[i])
        let y = b.packets.offsets[i]..<(b.packets.offsets[i] + b.packets.sizes[i])
        if try fa.bytes(x) != fb.bytes(y) { return false }
    }
    return true
}

/// The chapters AVFoundation reads (QuickTime chapter tracks only).
private func avChapters(_ url: URL) async throws -> [Chapter] {
    let asset = AVURLAsset(url: url)
    let languages = try await asset.load(.availableChapterLocales).map(\.identifier)
    let groups = try await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: languages.isEmpty ? ["en"] : languages)
    var out: [Chapter] = []
    for group in groups {
        let item = group.items.first { $0.commonKey == .commonKeyTitle }
        let title = try await item?.load(.stringValue) ?? ""
        out.append(Chapter(start: group.timeRange.start.seconds, title: title))
    }
    return out
}

private func matches(_ a: [Chapter]?, _ b: [Chapter], within: Double = 0.001) -> Bool {
    guard let a else { return false }
    return ChapterList.same(a, b, within: within)
}

// MARK: Reading and faults

@Test func readsBothLists() async throws {
    let url = try book()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let list: [(Double, String)] = [(0, "Opening"), (10, "The middle"), (20.5, "Café at the end")]
    try Fixtures.addQuickTimeChapters(url, list)
    try Fixtures.addNeroChapters(url, list)
    let (qt, nero) = try lists(url)
    #expect(matches(qt, chapters(list)))
    #expect(matches(nero, chapters(list)))
    #expect(try QuickCheck.findings(for: url).isEmpty)
    #expect(try Mender.plannedChapters(for: url) == nil)
    // The hand-built track is a real chapter track: AVFoundation reads it.
    #expect(matches(try await avChapters(url), chapters(list), within: 0.01))
}

@Test func aFileWithoutChapterListsHasNoChapterFindings() throws {
    let url = try book()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    #expect(try lists(url).quickTime == nil && lists(url).nero == nil)
    #expect(try QuickCheck.findings(for: url).isEmpty)
    #expect(try Mender.plannedChapters(for: url) == nil)
    #expect(ChapterList.faults(quickTime: nil, nero: nil, soundDuration: 30).isEmpty)
}

@Test func disagreeingListsAreFound() throws {
    let url = try book()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.addQuickTimeChapters(url, [(0, "A"), (10, "B"), (20, "C")])
    try Fixtures.addNeroChapters(url, [(0, "A"), (12, "B"), (20, "C")])
    let found = try QuickCheck.findings(for: url)
    #expect(found.map(\.fault) == [.chaptersDisagree])
    #expect(found[0].detail?.contains("chapter 2") == true)

    let a = chapters([(0, "A"), (10, "B")])
    #expect(ChapterList.faults(quickTime: a, nero: chapters([(0, "A"), (10.9, "B")]), soundDuration: 30).isEmpty)
    let fewer = ChapterList.faults(quickTime: a, nero: chapters([(0, "A")]), soundDuration: 30)
    #expect(fewer.map(\.fault) == [.chaptersDisagree])
}

@Test func pastTheEndIsBroken() throws {
    let url = try book()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.addNeroChapters(url, [(0, "A"), (10, "B"), (40, "C")])
    let found = try QuickCheck.findings(for: url)
    #expect(found == [Finding(fault: .chaptersBroken, detail: "Nero list: chapter 3 starts after the end", spans: [])])

    let qt = ChapterList.faults(quickTime: chapters([(0, "A"), (31, "B"), (40, "C")]), nero: nil, soundDuration: 30)
    #expect(qt.map(\.detail) == ["QuickTime list: chapter 2 starts after the end"])
    let empty = ChapterList.faults(quickTime: chapters([(0, "A"), (10, "B"), (10, "C")]), nero: nil, soundDuration: 30)
    #expect(empty.map(\.detail) == ["QuickTime list: chapter 2 has no length"])
}

@Test func wrappedIsBroken() {
    // 23:50:00 then 00:05:00 in a 26 hour book: the second start is 24:05:00.
    let wrapped = chapters([(0, "A"), (85_800, "B"), (300, "C"), (3600, "D")])
    let found = ChapterList.faults(quickTime: nil, nero: wrapped, soundDuration: 26 * 3600)
    #expect(found == [Finding(fault: .chaptersBroken, detail: "Nero list: chapter 3 has wrapped past 24 hours", spans: [])])
    #expect(ChapterList.cleaned(wrapped, soundDuration: 26 * 3600)
        == chapters([(0, "A"), (85_800, "B"), (86_700, "C"), (90_000, "D")]))
    // In a book under 24 hours a start that goes back is not a wrap.
    let backwards = chapters([(0, "A"), (5000, "B"), (10, "C")])
    #expect(ChapterList.faults(quickTime: nil, nero: backwards, soundDuration: 20 * 3600).map(\.detail)
        == ["Nero list: chapter 3 starts before chapter 2"])
    #expect(ChapterList.cleaned(backwards, soundDuration: 20 * 3600) == backwards)
    // Nor is one that would land past the end of the sound.
    #expect(!ChapterList.wrapped(10, after: 5000, soundDuration: 86_405))
    #expect(ChapterList.wrapped(10, after: 5000, soundDuration: 86_415))
    #expect(!ChapterList.wrapped(10, after: 86_415, soundDuration: 100_000))
}

@Test func aBackwardStartInAShortBookIsRefused() throws {
    let url = try book()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.addNeroChapters(url, [(0, "A"), (20, "B"), (10, "C")])
    #expect(try QuickCheck.findings(for: url).map(\.detail) == ["Nero list: chapter 3 starts before chapter 2"])
    let before = try SafeUpdate.sha256(of: url)
    let outcome = try Mender.mend(url, only: [.chapters])
    #expect(outcome.mended.isEmpty)
    #expect(outcome.refused.map(\.0) == [.chaptersBroken])
    #expect(outcome.refused.first?.1 == "the chapters cannot be put in order")
    #expect(try Mender.plannedChapters(for: url) == nil)
    #expect(try SafeUpdate.sha256(of: url) == before)
}

@Test func cleanedDropsMergesAndUnwraps() {
    let input = chapters([
        (0, "One"), (3600, "Two"), (3600, "Three"), (86_390, "Four"),
        (10, "Five"), (200, "Six"), (200_000, "Seven"),
    ])
    let expected = chapters([(0, "One"), (3600, "Three"), (86_390, "Four"), (86_410, "Five"), (86_600, "Six")])
    #expect(ChapterList.cleaned(input, soundDuration: 100_000) == expected)
    // A last chapter that starts at the very end has no length and goes.
    #expect(ChapterList.cleaned(chapters([(0, "A"), (30, "B")]), soundDuration: 30) == chapters([(0, "A")]))
}

@Test func chosenPrefersAWholeList() {
    let good = chapters([(0, "A"), (10, "B")])
    let past = chapters([(0, "X"), (40, "Y")])
    let twicePast = chapters([(0, "X"), (40, "Y"), (50, "Z")])
    #expect(ChapterList.chosen(quickTime: good, nero: past, soundDuration: 30) == good)
    #expect(ChapterList.chosen(quickTime: past, nero: good, soundDuration: 30) == good)
    #expect(ChapterList.chosen(quickTime: twicePast, nero: past, soundDuration: 30) == past)
    #expect(ChapterList.chosen(quickTime: past, nero: twicePast, soundDuration: 30) == past)
    #expect(ChapterList.chosen(quickTime: past, nero: past + [], soundDuration: 30) == past)
    #expect(ChapterList.chosen(quickTime: nil, nero: past, soundDuration: 30) == past)
    #expect(ChapterList.chosen(quickTime: nil, nero: nil, soundDuration: 30).isEmpty)
}

// MARK: Mending

@Test func mendWritesTheChosenListToBoth() async throws {
    let url = try book()
    let original = tempURL("original.m4b")
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: original); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    // The QuickTime list has a chapter of no length; the Nero list is whole, with other titles.
    try Fixtures.addQuickTimeChapters(url, [(0, "A"), (10, "B"), (10, "C"), (20, "D")])
    let nero: [(Double, String)] = [(0, "Alpha"), (10, "Beta"), (20, "Gamma")]
    try Fixtures.addNeroChapters(url, nero)
    try FileManager.default.copyItem(at: url, to: original)
    let shaBefore = try SafeUpdate.sha256(of: url)
    let (qt0, nero0) = try lists(url)
    let chosen = ChapterList.chosen(quickTime: qt0, nero: nero0, soundDuration: try MP4Audio(url).soundDuration)
    #expect(matches(chosen, chapters(nero)))
    #expect(try Mender.plannedChapters(for: url) == ChapterList.cleaned(chosen, soundDuration: try MP4Audio(url).soundDuration))

    let outcome = try Mender.mend(url, only: [.chapters])
    #expect(Set(outcome.mended) == [.chaptersDisagree, .chaptersBroken])
    #expect(outcome.refused.isEmpty)
    let (qt, neroAfter) = try lists(url)
    #expect(matches(qt, chosen))
    #expect(matches(neroAfter, chosen))
    #expect(try QuickCheck.findings(for: url).isEmpty)
    #expect(try soundIsUntouched(original, url))
    // The new titles are in an mdat appended at the end, and players read them.
    #expect(try topTypes(url) == (try topTypes(original)) + ["mdat"])
    #expect(matches(try await avChapters(url), chosen, within: 0.01))
    #expect(try Mender.mend(url, only: [.chapters]).undo == nil)

    let undo = try #require(outcome.undo)
    #expect(undo.originalLayout?.map(\.type) == (try topTypes(original)))
    try Undo.revert(url, with: undo)
    #expect(try SafeUpdate.sha256(of: url) == shaBefore)
}

@Test func aQuickTimeListThatOnlyLosesChaptersKeepsItsOwnSamples() async throws {
    let url = try book()
    let original = tempURL("original.m4b")
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: original); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.addQuickTimeChapters(url, [(0, "A"), (10, "B"), (10, "C"), (20, "D"), (45, "E")])
    try FileManager.default.copyItem(at: url, to: original)
    let shaBefore = try SafeUpdate.sha256(of: url)
    let expected = chapters([(0, "A"), (10, "C"), (20, "D")])
    #expect(try Mender.plannedChapters(for: url) == expected)

    let outcome = try Mender.mend(url, only: [.chapters])
    #expect(outcome.mended == [.chaptersBroken])
    #expect(matches(try lists(url).quickTime, expected))
    #expect(try lists(url).nero == nil)
    #expect(try topTypes(url) == (try topTypes(original)))
    #expect(try MappedFile(url).count == (try MappedFile(original).count))
    #expect(try soundIsUntouched(original, url))
    #expect(matches(try await avChapters(url), expected, within: 0.01))
    try Undo.revert(url, with: try #require(outcome.undo))
    #expect(try SafeUpdate.sha256(of: url) == shaBefore)
}

@Test func oneListIsCleanedAndNoneAdded() throws {
    let url = try book()
    let original = tempURL("original.m4b")
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: original); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.addNeroChapters(url, [(0, "A"), (10, "B"), (10, "C"), (40, "D")])
    try FileManager.default.copyItem(at: url, to: original)
    let outcome = try Mender.mend(url)
    #expect(outcome.mended == [.chaptersBroken])
    let (qt, nero) = try lists(url)
    #expect(qt == nil)
    #expect(nero == chapters([(0, "A"), (10, "C")]))
    #expect(try QuickCheck.findings(for: url).isEmpty)
    #expect(try soundIsUntouched(original, url))
    #expect(try topTypes(url) == (try topTypes(original)))
    try Undo.revert(url, with: try #require(outcome.undo))
    #expect(try SafeUpdate.sha256(of: url) == (try SafeUpdate.sha256(of: original)))
}

@Test func chaptersLengthAndIndexInOneMend() async throws {
    let url = try book()
    let original = tempURL("original.m4b")
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: original); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.addQuickTimeChapters(url, [(0, "A"), (40, "B")])
    try Fixtures.addNeroChapters(url, [(0, "One"), (15, "Two")])
    try Fixtures.moveIndexToEnd(url)
    try Fixtures.setMovieDuration(url, seconds: 10)
    try FileManager.default.copyItem(at: url, to: original)
    let shaBefore = try SafeUpdate.sha256(of: url)
    #expect(Set(try QuickCheck.findings(for: url).map(\.fault))
        == [.indexAtEnd, .wrongLength, .chaptersDisagree, .chaptersBroken])

    let outcome = try Mender.mend(url, only: [.index, .length, .chapters])
    #expect(Set(outcome.mended) == [.indexAtEnd, .wrongLength, .chaptersDisagree, .chaptersBroken])
    let expected = chapters([(0, "One"), (15, "Two")])
    #expect(matches(try lists(url).quickTime, expected))
    #expect(matches(try lists(url).nero, expected))
    #expect(try QuickCheck.findings(for: url).isEmpty)
    #expect(try topTypes(url).prefix(2).elementsEqual(["ftyp", "moov"]))
    #expect(try soundIsUntouched(original, url))
    #expect(matches(try await avChapters(url), expected, within: 0.01))

    let undo = try #require(outcome.undo)
    try Undo.revert(url, with: undo)
    #expect(try SafeUpdate.sha256(of: url) == shaBefore)
}

@Test func aDryRunChangesNothing() throws {
    let url = try book()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.addNeroChapters(url, [(0, "A"), (40, "B")])
    let before = try SafeUpdate.sha256(of: url)
    let outcome = try Mender.mend(url, only: [.chapters], dryRun: true)
    #expect(outcome.mended == [.chaptersBroken])
    #expect(outcome.undo == nil)
    #expect(try SafeUpdate.sha256(of: url) == before)
}

// MARK: Only text tracks, edit lists, unreadable lists, long titles

/// The bytes of every track but the audio and the chapter text track.
private func otherTracks(_ url: URL) throws -> [Data] {
    let f = try MappedFile(url)
    let audio = try MP4Audio(url)
    let text = try ChapterTrack.find(in: f, moov: audio.moov)?.trak.start
    let audioTrak = try MP4Audio.audioTrack(of: audio.moov, in: f)?.trak.start
    return try Boxes.children(of: audio.moov.body, in: f)
        .filter { $0.type == "trak" && $0.start != text && $0.start != audioTrak }
        .map { try f.bytes($0.start..<($0.start + $0.size)) }
}

@Test func aPictureTrackNamedFirstIsSkippedAndLeftAlone() async throws {
    let url = try book()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.addQuickTimeChapters(url, [(0, "A"), (10, "B"), (10, "C"), (20, "D")], pictureFirst: true)
    #expect(matches(try lists(url).quickTime, chapters([(0, "A"), (10, "B"), (10, "C"), (20, "D")])))
    let pictures = try otherTracks(url)
    #expect(pictures.count == 1)
    let outcome = try Mender.mend(url, only: [.chapters])
    #expect(outcome.mended == [.chaptersBroken])
    #expect(matches(try lists(url).quickTime, chapters([(0, "A"), (10, "C"), (20, "D")])))
    #expect(try otherTracks(url) == pictures)
}

private func elst(_ url: URL) throws -> [(UInt64, Int64)]? {
    let f = try MappedFile(url)
    return try ChapterTrack.find(in: f, moov: try MP4Audio(url).moov)?.editList?.segments.map { ($0.duration, $0.mediaTime) }
}

@Test func aPlainEditListIsKeptAsLongAsTheTrack() async throws {
    let url = try book()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.addQuickTimeChapters(url, [(0, "A"), (10, "B"), (40, "C")], editList: [(5, 0)])
    let outcome = try Mender.mend(url, only: [.chapters])
    #expect(outcome.mended == [.chaptersBroken])
    #expect(matches(try lists(url).quickTime, chapters([(0, "A"), (10, "B")])))
    let f = try MappedFile(url)
    let mvhd = try #require(try Boxes.find(["moov", "mvhd"], in: f))
    let movieScale = Double(try f.u32(at: mvhd.body.lowerBound + 12))
    let segments = try #require(try elst(url))
    #expect(segments.count == 1 && segments[0].1 == 0)
    #expect(segments[0].0 == UInt64((try MP4Audio(url).soundDuration * movieScale).rounded()))
    #expect(matches(try await avChapters(url), chapters([(0, "A"), (10, "B")]), within: 0.01))
}

@Test func anEditListThatShiftsTheTrackIsRefusedButNeroIsMended() throws {
    let url = try book()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.addQuickTimeChapters(url, [(0, "A"), (10, "B"), (10, "C")], editList: [(30_000, 500)])
    try Fixtures.addNeroChapters(url, [(0, "X"), (10, "Y"), (40, "Z")])
    let qtBefore = try lists(url).quickTime
    let outcome = try Mender.mend(url, only: [.chapters])
    #expect(outcome.mended == [.chaptersBroken])
    #expect(Set(outcome.refused.map(\.0)) == [.chaptersBroken, .chaptersDisagree])
    #expect(outcome.refused.allSatisfy { $0.1 == "chapter track has an edit list" })
    #expect(try lists(url).quickTime == qtBefore)
    #expect(try lists(url).nero == chapters([(0, "A"), (10, "C")]))
}

@Test func aFirstChapterAfterTheStartStillMendsNero() throws {
    let url = try book()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    // QuickTime has two broken chapters, Nero one, so Nero is chosen; it starts at 5 s.
    try Fixtures.addQuickTimeChapters(url, [(0, "A"), (40, "B"), (50, "C")])
    try Fixtures.addNeroChapters(url, [(5, "X"), (15, "Y"), (15, "Z")])
    let qtBefore = try lists(url).quickTime
    let outcome = try Mender.mend(url, only: [.chapters])
    #expect(outcome.mended == [.chaptersBroken])
    #expect(outcome.refused.map(\.0) == [.chaptersBroken, .chaptersDisagree])
    #expect(outcome.refused.allSatisfy { $0.1 == "the first chapter does not start at the beginning" })
    #expect(try lists(url).nero == chapters([(5, "X"), (15, "Z")]))
    #expect(try lists(url).quickTime == qtBefore)
}

@Test func anUnreadableNeroListIsReportedAndTheIndexStillMoves() throws {
    let url = try book()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.addNeroChapters(url, [(0, "A"), (10, "B")])
    // Claim 200 chapters in a list that holds two.
    var d = try Data(contentsOf: url)
    let at = try #require(d.range(of: Data("chpl".utf8))).lowerBound
    d[at + 4 + 8] = 200
    try d.write(to: url)
    try Fixtures.moveIndexToEnd(url)
    #expect(throws: MP4Error.self) { try lists(url) }
    let found = try QuickCheck.findings(for: url)
    #expect(found.map(\.fault) == [.indexAtEnd, .chaptersBroken])
    #expect(found.last?.detail == "Nero list cannot be read")
    let outcome = try Mender.mend(url)
    #expect(outcome.mended == [.indexAtEnd])
    #expect(outcome.refused.map(\.0) == [.chaptersBroken])
    #expect(outcome.refused.first?.1 == "the Nero list cannot be read")
    #expect(try topTypes(url).prefix(2).elementsEqual(["ftyp", "moov"]))
}

@Test func aLongTitleIsCutForTheNeroList() throws {
    let url = try book()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    let long = String(repeating: "é", count: 150) // 300 bytes of UTF-8
    try Fixtures.addQuickTimeChapters(url, [(0, long), (10, "B")])
    try Fixtures.addNeroChapters(url, [(0, "A"), (12, "B")])
    let outcome = try Mender.mend(url, only: [.chapters])
    #expect(outcome.mended == [.chaptersDisagree])
    let (qt, nero) = try lists(url)
    #expect(qt?.first?.title == long)
    #expect(nero?.first?.title == String(repeating: "é", count: 127))
    #expect(nero.map { ChapterList.same($0, chapters([(0, String(repeating: "é", count: 127)), (10, "B")])) } == true)
    #expect(try QuickCheck.findings(for: url).isEmpty)
    #expect(try Mender.mend(url, only: [.chapters]).undo == nil)
}

@Test func aLastBoxOfSizeZeroIsGivenItsSizeAndTheMendCanBeUndone() throws {
    let url = try book()
    let original = tempURL("original.m4b")
    defer {
        for u in [url, original, Undo.fileURL(for: url)] { try? FileManager.default.removeItem(at: u) }
    }
    try Fixtures.addQuickTimeChapters(url, [(0, "A"), (10, "B"), (10, "C"), (20, "D")])
    try Fixtures.addNeroChapters(url, [(0, "Alpha"), (10, "Beta"), (20, "Gamma")])
    // The last top-level box says size 0: it runs to the end of the file.
    let f = try MappedFile(url)
    let last = try #require(try Boxes.children(of: 0..<f.count, in: f).last)
    #expect(last.type == "mdat")
    let h = try FileHandle(forUpdating: url)
    try h.seek(toOffset: UInt64(last.start))
    try h.write(contentsOf: Data([0, 0, 0, 0]))
    try h.close()
    try FileManager.default.copyItem(at: url, to: original)
    let shaBefore = try SafeUpdate.sha256(of: url)
    let typesBefore = try topTypes(url)

    let outcome = try Mender.mend(url, only: [.chapters])
    #expect(Set(outcome.mended) == [.chaptersDisagree, .chaptersBroken])
    #expect(try topTypes(url) == typesBefore + ["mdat"])
    #expect(try soundIsUntouched(original, url))
    let undo = try #require(outcome.undo)
    #expect(undo.originalLayout?.map(\.type) == typesBefore)
    try Undo.revert(url, with: undo)
    #expect(try SafeUpdate.sha256(of: url) == shaBefore)
}

@Test func aLastBoxOfSizeZeroTooLargeToBeGivenItsSizeIsRefused() throws {
    let url = try book()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    try Fixtures.addQuickTimeChapters(url, [(0, "A"), (10, "B"), (10, "C"), (20, "D")])
    try Fixtures.addNeroChapters(url, [(0, "Alpha"), (10, "Beta"), (20, "Gamma")])
    let f = try MappedFile(url)
    let last = try #require(try Boxes.children(of: 0..<f.count, in: f).last)
    let h = try FileHandle(forUpdating: url)
    try h.seek(toOffset: UInt64(last.start))
    try h.write(contentsOf: Data([0, 0, 0, 0]))
    // Sparse: the last box now runs past 4 GB, and takes next to no room on disk.
    try h.truncate(atOffset: UInt64(UInt32.max) + (1 << 20))
    try h.close()
    #expect(try Boxes.children(of: 0..<(try MappedFile(url).count), in: try MappedFile(url)).last!.size > Int(UInt32.max))
    let modified = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date

    let outcome = try Mender.mend(url, only: [.chapters])
    #expect(outcome.mended.isEmpty)
    #expect(Set(outcome.refused.map(\.0)) == [.chaptersDisagree, .chaptersBroken])
    #expect(outcome.refused.allSatisfy { $0.1.contains("no stated size") })
    // Not written: neither changed in place nor replaced.
    #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date == modified)
    #expect(try MappedFile(url).u32(at: last.start) == 0)
}

// MARK: Crafted files

@Test func aChapterMendOfSoundTooLongToCountRefusesTheBook() throws {
    let url = try book()
    defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: Undo.fileURL(for: url)) }
    // A QuickTime list with a chapter of no length, so it must be written again.
    try Fixtures.addQuickTimeChapters(url, [(0, "A"), (10, "B"), (10, "C"), (20, "D")])
    try Fixtures.addNeroChapters(url, [(0, "Alpha"), (10, "Beta"), (20, "Gamma")])
    try Fixtures.stretchSound(url)
    let sound = try MP4Audio(url).soundDuration
    #expect(sound > 1e16)
    let before = try Data(contentsOf: url)

    let outcome = try Mender.mend(url, only: [.chapters])
    #expect(outcome.refused.contains { $0.1 == "the chapter times are too large for the chapter track" }, "\(outcome.refused)")
    #expect(outcome.mended.isEmpty)
    #expect(try Data(contentsOf: url) == before)
}
