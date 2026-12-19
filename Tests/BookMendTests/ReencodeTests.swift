import AVFoundation
import Foundation
import Testing
@testable import BookMend
import BookMendFixtures

private func tempDir() throws -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("bookmend-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

private func hidden(in dir: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix(".") }
}

/// A book of a 44.1 kHz stereo part and then a 22.05 kHz mono part, two sample descriptions.
private func mixedBook(in dir: URL, name: String = "mixed.m4b") throws -> URL {
    let first = dir.appendingPathComponent("first.m4a"), second = dir.appendingPathComponent("second.m4a")
    try Fixtures.makeAAC(at: first, seconds: 6)
    try Fixtures.makeAAC(at: second, seconds: 4, sampleRate: 22050, channels: 1)
    let url = dir.appendingPathComponent(name)
    try Fixtures.joinParts(first, second, to: url)
    try FileManager.default.removeItem(at: first)
    try FileManager.default.removeItem(at: second)
    return url
}

/// Runs `work` on a thread of its own: a re-encode blocks, so it is kept off the cooperative pool.
private func offPool<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { done in
        Thread { done.resume(with: Result { try work() }) }.start()
    }
}

/// The sound's playable length, as AVFoundation decodes it (priming left out).
private func playableLength(_ url: URL) async throws -> Double {
    let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).first)
    return try await track.load(.timeRange).duration.seconds
}

private func userData(_ url: URL) throws -> Data? {
    let audio = try MP4Audio(url)
    let f = try ByteReader(url)
    guard let udta = try Boxes.child("udta", of: audio.moov, in: f) else { return nil }
    return try f.bytes(udta.start..<(udta.start + udta.size))
}

private func fileType(_ url: URL) throws -> Data? {
    let f = try ByteReader(url)
    guard let ftyp = try Boxes.children(of: 0..<f.count, in: f).first, ftyp.type == "ftyp" else { return nil }
    return try f.bytes(ftyp.start..<(ftyp.start + ftyp.size))
}

private func lists(_ url: URL) throws -> (quickTime: [Chapter]?, nero: [Chapter]?) {
    let audio = try MP4Audio(url)
    let f = try ByteReader(url)
    return (try ChapterList.quickTime(f, audio), try ChapterList.nero(f, audio))
}

private func chapters(_ list: [(Double, String)]) -> [Chapter] {
    list.map { Chapter(start: $0.0, title: $0.1) }
}

/// Decodes cleanly through, with one sample description.
private func isClean(_ url: URL) throws -> Bool {
    let listen = try ListenThrough.findings(for: url)
    return try MP4Audio(url).sampleEntryCount == 1 && listen.listened && listen.findings.isEmpty
}

@Test func partAt22kBecomes44k() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("book.m4b")
    try Fixtures.makeAAC(at: url, seconds: 10, sampleRate: 22050, channels: 1)
    let original = try Data(contentsOf: url)
    let length = try await playableLength(url)

    let kept = try await offPool { try Reencode.reencode(url, to: AudioTarget(sampleRate: 44100, channels: 2, bitRate: 128_000)) }

    #expect(kept == dir.appendingPathComponent("book.before-bookmend.m4b"))
    #expect(try Data(contentsOf: kept) == original)
    let config = try #require(try MP4Audio(url).config)
    #expect(config.sampleRate == 44100 && config.channels == 2)
    #expect(try isClean(url))
    #expect(abs(try await playableLength(url) - length) <= 0.010)
    #expect(try hidden(in: dir).isEmpty)
}

@Test func tagsCoverAndChaptersCarryOver() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("book.m4b")
    try Fixtures.makeAAC(at: url, seconds: 30)
    try Fixtures.addTags(url, title: "A Book", cover: Data([0xFF, 0xD8, 0xFF, 0xE0] + Array(repeating: 0x42, count: 600)))
    let list: [(Double, String)] = [(0, "Opening"), (10.5, "Middle"), (20.25, "End")]
    try Fixtures.addQuickTimeChapters(url, list)
    try Fixtures.addNeroChapters(url, list)
    let udta = try #require(try userData(url))

    _ = try await offPool { try Reencode.reencode(url, to: try Reencode.target(matching: url)) }

    #expect(try userData(url) == udta)
    let quickTime = try #require(try lists(url).quickTime)
    #expect(quickTime.map(\.title) == list.map(\.1))
    #expect(zip(quickTime, list).allSatisfy { abs($0.start - $1.0) <= 0.010 })
    // AVFoundation finds the chapter track through the audio track's chapter list association.
    let asset = AVURLAsset(url: url)
    let languages = try await asset.load(.availableChapterLocales).map(\.identifier)
    let groups = try await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: languages.isEmpty ? ["en"] : languages)
    #expect(groups.count == list.count)
    for (group, (start, title)) in zip(groups, list) {
        #expect(abs(group.timeRange.start.seconds - start) <= 0.010)
        let item = group.items.first { $0.commonKey == .commonKeyTitle }
        #expect(try await item?.load(.stringValue) == title)
    }
    #expect(try isClean(url))
}

@Test func aSingleMP3HasNothingToReencodeAndIsNotRefused() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("book.mp3")
    let original = Fixtures.makeMP3(frames: 200)
    try original.write(to: url)

    // One MP3 file is one format: there is nothing mixed to refuse.
    let outcome = try Mender.mend(url, only: [.reencode])

    #expect(outcome.refused.isEmpty)
    #expect(outcome.mended.isEmpty && outcome.kept == nil)
    #expect(throws: Reencode.Refused("MP3 books are not re-encoded")) {
        try Reencode.reencode(url, to: AudioTarget(sampleRate: 44100, channels: 1, bitRate: 64_000))
    }
    #expect(try Data(contentsOf: url) == original)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["book.mp3"])
}

@Test func notRunWithoutAsking() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try mixedBook(in: dir)
    let original = try Data(contentsOf: url)

    let outcome = try Mender.mend(url)

    #expect(!outcome.mended.contains(.mixedFormats) && outcome.kept == nil)
    #expect(try Data(contentsOf: url) == original)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["mixed.m4b"])
}

@Test func mixedEntriesBecomeOne() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try mixedBook(in: dir)
    try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
    #expect(setxattr(url.path, "com.example.note", "kept", 4, 0, 0) == 0)
    #expect(try MP4Audio(url).sampleEntryCount == 2)
    let original = try Data(contentsOf: url)
    let length = try await playableLength(url)

    let outcome = try await offPool { try Mender.mend(url, only: [.reencode]) }

    #expect(outcome.mended == [.mixedFormats])
    #expect(outcome.refused.isEmpty)
    #expect(outcome.undo == nil)
    let kept = try #require(outcome.kept)
    #expect(kept.lastPathComponent == "mixed.before-bookmend.m4b")
    #expect(try Data(contentsOf: kept) == original)
    #expect(try isClean(url))
    let config = try #require(try MP4Audio(url).config)
    #expect(config.sampleRate == 44100 && config.channels == 2)
    #expect(abs(try await playableLength(url) - length) <= 0.010)
    let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(perms == 0o640)
    var note = [UInt8](repeating: 0, count: 4)
    #expect(getxattr(url.path, "com.example.note", &note, 4, 0, 0) == 4 && note == Array("kept".utf8))
    #expect(try hidden(in: dir).isEmpty)
    // Nothing is left to mend, so a second call changes nothing.
    let again = try await offPool { try Mender.mend(url, only: [.reencode]) }
    #expect(again.mended.isEmpty && again.refused.isEmpty && again.kept == nil)
}

@Test func reencodeRunsAloneAndLeavesTheRest() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try mixedBook(in: dir)
    try Fixtures.addNeroChapters(url, [(0, "One"), (5, "Two")])
    // Claim 200 chapters in a list that holds two: it cannot be read, so it is carried over.
    var d = try Data(contentsOf: url)
    let at = try #require(d.range(of: Data("chpl".utf8))).lowerBound
    d[at + 4 + 8] = 200
    try d.write(to: url)
    try Fixtures.moveIndexToEnd(url)

    let outcome = try await offPool { try Mender.mend(url, only: Set(Mend.allCases)) }

    #expect(outcome.mended == [.mixedFormats])
    #expect(outcome.kept != nil && outcome.undo == nil)
    // The index is at the front of the fresh file.
    #expect(!(try MP4Audio(url).indexAtEnd))
    #expect(outcome.refused.map(\.0) == [.chaptersBroken])
    #expect(outcome.refused.allSatisfy { $0.1 == "run the mend again after re-encoding" })
}

@Test func dryRunWritesNothing() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try mixedBook(in: dir)
    let original = try Data(contentsOf: url)

    let outcome = try Mender.mend(url, only: [.reencode], dryRun: true)

    #expect(outcome.mended == [.mixedFormats] && outcome.kept == nil)
    #expect(try Data(contentsOf: url) == original)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["mixed.m4b"])
}

@Test func earlierOriginalStillKeptIsRefused() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try mixedBook(in: dir)
    let original = try Data(contentsOf: url)
    let earlier = dir.appendingPathComponent("mixed.before-bookmend.m4b")
    try Data("earlier".utf8).write(to: earlier)

    let outcome = try await offPool { try Mender.mend(url, only: [.reencode]) }

    #expect(outcome.mended.isEmpty && outcome.kept == nil)
    #expect(outcome.refused.map(\.0) == [.mixedFormats])
    #expect(outcome.refused.first?.1 == "an earlier original is still kept beside this file")
    #expect(try Data(contentsOf: url) == original)
    #expect(try Data(contentsOf: earlier) == Data("earlier".utf8))
    #expect(try hidden(in: dir).isEmpty)
}

@Test func oneFormatIsNotReencoded() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("book.m4b")
    try Fixtures.makeAAC(at: url, seconds: 5)
    let original = try Data(contentsOf: url)

    let outcome = try Mender.mend(url, only: [.reencode])

    #expect(outcome.mended.isEmpty && outcome.refused.isEmpty && outcome.kept == nil)
    #expect(try Data(contentsOf: url) == original)
}

@Test func linkIsRefused() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try mixedBook(in: dir)
    let link = dir.appendingPathComponent("link.m4b")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)

    #expect(throws: SafeUpdateError.notARegularFile("link.m4b")) { try Mender.mend(link, only: [.reencode]) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == ["link.m4b", "mixed.m4b"])
}

@Test func neroOnlyBookGetsNoChapterTrack() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try mixedBook(in: dir)
    let list: [(Double, String)] = [(0, "One"), (5, "Two")]
    try Fixtures.addNeroChapters(url, list)

    let outcome = try await offPool { try Mender.mend(url, only: [.reencode]) }

    #expect(outcome.mended == [.mixedFormats] && outcome.refused.isEmpty)
    let after = try lists(url)
    #expect(after.quickTime == nil)
    #expect(after.nero == chapters(list))
    #expect(try isClean(url))
}

@Test func disagreeingNeroListTakesTheChosenList() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try mixedBook(in: dir)
    try Fixtures.addQuickTimeChapters(url, [(0, "One"), (5, "Two")])
    try Fixtures.addNeroChapters(url, [(0, "One"), (8, "Two")])

    let outcome = try await offPool { try Mender.mend(url, only: [.reencode]) }

    #expect(outcome.mended == [.mixedFormats] && outcome.refused.isEmpty)
    let after = try lists(url)
    #expect(after.nero == chapters([(0, "One"), (5, "Two")]))
    #expect(after.quickTime?.map(\.title) == ["One", "Two"])
    #expect(try QuickCheck.findings(for: url).isEmpty)
}

@Test func targetMatchesTheFirstPart() throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try mixedBook(in: dir)
    let audio = try MP4Audio(url)
    let average = Double(audio.packets.sizes.reduce(0, +) * 8) / audio.soundDuration

    let target = try Reencode.target(matching: url)

    #expect(target.sampleRate == 44100 && target.channels == 2)
    // A quiet tone encodes small: under 28 kbps on average, so the 32 kbps floor applies.
    #expect(average < 28_000)
    #expect(target.bitRate == 32_000)
}

@Test func damagedSoundIsRefused() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try mixedBook(in: dir)
    try Fixtures.corrupt(url, packets: 20..<40)
    let original = try Data(contentsOf: url)

    let outcome = try await offPool { try Mender.mend(url, only: [.reencode]) }

    #expect(outcome.mended.isEmpty && outcome.kept == nil)
    #expect(outcome.refused.map(\.0) == [.mixedFormats])
    #expect(outcome.refused.first?.1 == "the sound could not be read through")
    #expect(try Data(contentsOf: url) == original)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["mixed.m4b"])
}

@Test func fileTypeIsKept() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("book.m4b")
    try Fixtures.makeAAC(at: url, seconds: 5, sampleRate: 22050, channels: 1)
    let ftyp = try #require(try fileType(url))
    #expect(ftyp[8..<12] == Data("M4B ".utf8))

    _ = try await offPool { try Reencode.reencode(url, to: AudioTarget(sampleRate: 44100, channels: 2, bitRate: 128_000)) }

    #expect(try fileType(url) == ftyp)
    #expect(try isClean(url))
}

@Test func failedSwapLeavesTheOriginal() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("book.m4b")
    try Fixtures.makeAAC(at: url, seconds: 5, sampleRate: 22050, channels: 1)
    let original = try Data(contentsOf: url)

    let target = AudioTarget(sampleRate: 44100, channels: 2, bitRate: 128_000)
    await #expect(throws: Reencode.Refused("the new file could not take the original's name (\(POSIXError(.EIO)))")) {
        try await offPool {
            try Reencode.reencode(url, to: target, link: { Darwin.link($0.path, $1.path) == 0 ? 0 : errno },
                                  rename: { _, _ in EIO })
        }
    }

    #expect(try Data(contentsOf: url) == original)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["book.m4b"])
}

@Test func originalIsCopiedWhereHardLinksAreNotAvailable() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("book.m4b")
    try Fixtures.makeAAC(at: url, seconds: 5, sampleRate: 22050, channels: 1)
    let original = try Data(contentsOf: url)
    let target = AudioTarget(sampleRate: 44100, channels: 2, bitRate: 128_000)

    let kept = try await offPool {
        try Reencode.reencode(url, to: target, link: { _, _ in ENOTSUP },
                              rename: { Darwin.rename($0.path, $1.path) == 0 ? 0 : errno })
    }

    #expect(try Data(contentsOf: kept) == original)
    #expect(try MP4Audio(url).config?.sampleRate == 44100)
    #expect(try isClean(url))
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == ["book.before-bookmend.m4b", "book.m4b"])
}

@Test func failedSwapAfterCopyLeavesTheOriginal() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("book.m4b")
    try Fixtures.makeAAC(at: url, seconds: 5, sampleRate: 22050, channels: 1)
    let original = try Data(contentsOf: url)
    let target = AudioTarget(sampleRate: 44100, channels: 2, bitRate: 128_000)

    await #expect(throws: Reencode.Refused.self) {
        try await offPool { try Reencode.reencode(url, to: target, link: { _, _ in ENOTSUP }, rename: { _, _ in EIO }) }
    }

    #expect(try Data(contentsOf: url) == original)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["book.m4b"])
}

// MARK: The parts of a book that differ

/// A book in three parts: two at 44.1 kHz stereo and, between them, one at 22.05 kHz mono.
private func bookWithAnOddPart(in dir: URL) throws -> (main: [URL], odd: URL) {
    let a = dir.appendingPathComponent("01.m4a"), b = dir.appendingPathComponent("02.m4a"), c = dir.appendingPathComponent("03.m4a")
    try Fixtures.makeAAC(at: a, seconds: 6)
    try Fixtures.makeAAC(at: b, seconds: 3, sampleRate: 22050, channels: 1)
    try Fixtures.makeAAC(at: c, seconds: 7)
    return ([a, c], b)
}

@Test func onlyThePartsThatDifferAreReencodedToTheBooksFormat() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let (main, odd) = try bookWithAnOddPart(in: dir)
    let mainBytes = try main.map { try Data(contentsOf: $0) }
    let oddBytes = try Data(contentsOf: odd)
    let found = try Parts.findings(in: dir)
    #expect(found.map(\.fault) == [.mixedFormats], "\(found)")

    let dry = try await offPool { try Mender.reencodeParts(in: dir, dryRun: true) }
    #expect(dry.reencoded.map(\.name) == ["02.m4a"] && dry.reencoded.allSatisfy { $0.kept == nil })
    #expect(try Data(contentsOf: odd) == oddBytes)

    let outcome = try await offPool { try Mender.reencodeParts(in: dir) }
    #expect(outcome.refused.isEmpty)
    #expect(outcome.reencoded.map(\.name) == ["02.m4a"])
    let kept = try #require(outcome.reencoded.first?.kept)
    #expect(kept.resolvingSymlinksInPath() == dir.appendingPathComponent("02.before-bookmend.m4a").resolvingSymlinksInPath())
    #expect(try Data(contentsOf: kept) == oddBytes)
    let config = try #require(try MP4Audio(odd).config)
    #expect(config.sampleRate == 44100 && config.channels == 2)
    #expect(try main.map { try Data(contentsOf: $0) } == mainBytes)
    #expect(try Parts.findings(in: dir).isEmpty)
    #expect(try hidden(in: dir).isEmpty)
}

@Test func anMP3PartOfAMixedBookIsRefusedWithAReason() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try Fixtures.makeAAC(at: dir.appendingPathComponent("01.m4a"), seconds: 8)
    let mp3 = dir.appendingPathComponent("02.mp3")
    try Fixtures.makeMP3(frames: 100).write(to: mp3)
    let before = try Data(contentsOf: mp3)
    let outcome = try await offPool { try Mender.reencodeParts(in: dir) }
    #expect(outcome.reencoded.isEmpty)
    #expect(outcome.refused.map(\.name) == ["02.mp3"])
    #expect(outcome.refused.first?.reason == "MP3 books are not re-encoded")
    #expect(try Data(contentsOf: mp3) == before)
}

// MARK: Durability

/// What a re-encode did to the disk, in order, recorded from its own thread.
private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func add(_ e: String) { lock.lock(); list.append(e); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return list }
}

@Test func theNewFileIsFlushedBeforeItTakesTheNameAndTheFolderAfter() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("book.m4b")
    try Fixtures.makeAAC(at: url, seconds: 5, sampleRate: 22050, channels: 1)
    let target = AudioTarget(sampleRate: 44100, channels: 2, bitRate: 128_000)
    let events = Events()

    _ = try await offPool {
        try Reencode.reencode(url, to: target, link: { Darwin.link($0.path, $1.path) == 0 ? 0 : errno },
                              rename: { from, to in
                                  events.add("rename \(from.lastPathComponent) \(to.lastPathComponent)")
                                  return Darwin.rename(from.path, to.path) == 0 ? 0 : errno
                              },
                              flush: { events.add("flush \($0.lastPathComponent)"); try SafeUpdate.flush($0) },
                              flushFolder: { events.add("folder \($0.lastPathComponent)") })
    }

    let all = events.all
    #expect(all.count == 3)
    guard all.count == 3 else { return }
    let temp = String(all[0].dropFirst("flush ".count))
    #expect(temp.hasPrefix(".bookmend-") && temp.hasSuffix(".m4b"))
    #expect(all[1] == "rename \(temp) book.m4b")
    #expect(all[2] == "folder \(dir.lastPathComponent)")
    #expect(try isClean(url))
}

@Test func aNewFileThatCannotBeFlushedLeavesTheOriginal() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("book.m4b")
    try Fixtures.makeAAC(at: url, seconds: 5, sampleRate: 22050, channels: 1)
    let original = try Data(contentsOf: url)
    let target = AudioTarget(sampleRate: 44100, channels: 2, bitRate: 128_000)

    await #expect(throws: POSIXError.self) {
        try await offPool {
            try Reencode.reencode(url, to: target, link: { Darwin.link($0.path, $1.path) == 0 ? 0 : errno },
                                  rename: { Darwin.rename($0.path, $1.path) == 0 ? 0 : errno },
                                  flush: { _ in throw POSIXError(.EIO) }, flushFolder: { _ in })
        }
    }

    #expect(try Data(contentsOf: url) == original)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["book.m4b"])
}

@Test func revertPutsTheOriginalBack() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("book.m4b")
    try Fixtures.makeAAC(at: url, seconds: 10, sampleRate: 22050, channels: 1)
    let before = try SafeUpdate.sha256(of: url)

    let kept = try await offPool { try Reencode.reencode(url, to: AudioTarget(sampleRate: 44100, channels: 2, bitRate: 128_000)) }
    #expect(try SafeUpdate.sha256(of: url) != before)

    try Reencode.revert(url)
    #expect(try SafeUpdate.sha256(of: url) == before)
    #expect(!FileManager.default.fileExists(atPath: kept.path))
    #expect(try hidden(in: dir).isEmpty)
}

@Test func revertWithoutOriginalRefuses() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("book.m4b")
    try Fixtures.makeAAC(at: url, seconds: 10, sampleRate: 22050, channels: 1)
    let kept = try await offPool { try Reencode.reencode(url, to: AudioTarget(sampleRate: 44100, channels: 2, bitRate: 128_000)) }
    try FileManager.default.removeItem(at: kept)
    let now = try SafeUpdate.sha256(of: url)

    #expect(throws: Reencode.RevertError.noOriginal(kept.path)) { try Reencode.revert(url) }
    #expect(try SafeUpdate.sha256(of: url) == now)
}

@Test func revertRefusesAKeptLinkOrFolder() async throws {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("book.m4b")
    try Fixtures.makeAAC(at: url, seconds: 10, sampleRate: 22050, channels: 1)
    let kept = try await offPool { try Reencode.reencode(url, to: AudioTarget(sampleRate: 44100, channels: 2, bitRate: 128_000)) }
    let real = dir.appendingPathComponent("real.m4b")
    try FileManager.default.moveItem(at: kept, to: real)
    let now = try SafeUpdate.sha256(of: url)

    try FileManager.default.createSymbolicLink(at: kept, withDestinationURL: real)
    #expect(throws: Reencode.RevertError.notAFile(kept.path)) { try Reencode.revert(url) }
    #expect(try SafeUpdate.sha256(of: url) == now)
    #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: kept.path)) != nil)

    try FileManager.default.removeItem(at: kept)
    try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: false)
    #expect(throws: Reencode.RevertError.notAFile(kept.path)) { try Reencode.revert(url) }
    #expect(try SafeUpdate.sha256(of: url) == now)
}
